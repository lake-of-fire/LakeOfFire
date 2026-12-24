import XCTest
import SwiftSoup
import LakeOfFireContent
@testable import LakeOfFireReader

private actor ReaderSnippetRecoveryTestRecorder {
    private(set) var republishCalls = 0
    private(set) var processCalls = 0

    func recordRepublishCall() {
        republishCalls += 1
    }

    func recordProcessCall() {
        processCalls += 1
    }
}

final class ReaderSnippetPipelineDiagnosticsTests: XCTestCase {
    func testCanonicalStoredReadabilityFallsBackToRecordDisplayTitleWhenHeadingIsEmpty() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/stored-reader-title"))
        let storedHTML = """
        <html><body class="readability-mode">
          <div id="reader-header"><h1 id="reader-title"></h1></div>
          <div id="reader-content"><p>本文を表示します。</p></div>
        </body></html>
        """

        let rebuilt = try XCTUnwrap(buildSnippetCanonicalReadabilityHTML(
            html: storedHTML,
            contentURL: url,
            fallbackTitle: "Saved record title"
        ))
        let document = try SwiftSoup.parse(rebuilt)

        XCTAssertEqual(try document.getElementById("reader-title")?.text(), "Saved record title")
        XCTAssertEqual(try document.getElementById("reader-content")?.text(), "本文を表示します。")
    }

    func testCanonicalStoredReadabilityUsesDocumentTitleWhenHeadingAndRecordTitleAreEmpty() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/document-title-fallback"))
        let blankRecord = HistoryRecord()
        blankRecord.url = url
        blankRecord.title = ""
        let storedHTML = """
        <html><head><title>Actual article title</title></head><body class="readability-mode">
          <div id="reader-header"><h1 id="reader-title"></h1></div>
          <div id="reader-content"><p>本文を表示します。</p></div>
        </body></html>
        """

        let rebuilt = try XCTUnwrap(rebuildCanonicalStoredReadabilityHTML(
            html: storedHTML,
            contentURL: url,
            content: blankRecord
        ))
        let document = try SwiftSoup.parse(rebuilt)

        XCTAssertEqual(try document.getElementById("reader-title")?.text(), "Actual article title")
    }

    func testCanonicalStoredReadabilityUsesFirstNonemptyArticleHeadingBeforeDocumentTitle() throws {
        let record = HistoryRecord()
        record.url = try XCTUnwrap(URL(string: "https://example.com/heading-fallback"))
        record.title = ""
        let html = """
        <html><head><title>Publisher</title></head><body class="readability-mode">
          <h1 id="reader-title"></h1>
          <div id="reader-content"><h1> </h1><h1><ruby>漢字<rt>かんじ</rt></ruby></h1><p>本文</p></div>
        </body></html>
        """
        let rebuilt = try XCTUnwrap(rebuildCanonicalStoredReadabilityHTML(html: html, contentURL: record.url, content: record))
        XCTAssertEqual(try SwiftSoup.parse(rebuilt).getElementById("reader-title")?.text(), "漢字")
    }

    func testCanonicalStoredReadabilityDoesNotFoldRubyReadingIntoTitle() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/ruby-reader-title"))
        let storedHTML = """
        <html><body class="readability-mode">
          <div id="reader-header"><h1 id="reader-title"><ruby>漢字<rt>かんじ</rt></ruby></h1></div>
          <div id="reader-content"><p>本文を表示します。</p></div>
        </body></html>
        """

        let record = HistoryRecord()
        record.url = url
        let legacyTitle = try XCTUnwrap(readerArticleTitleEvidence(from: storedHTML)?.legacyFlattenedTitle)
        for (savedTitle, expected) in [("", "漢字"), (legacyTitle, "漢字"), ("自分の見出し", "自分の見出し")] {
            record.title = savedTitle
            let rebuilt = try XCTUnwrap(rebuildCanonicalStoredReadabilityHTML(
                html: storedHTML,
                contentURL: url,
                content: record
            ))
            let document = try SwiftSoup.parse(rebuilt)
            XCTAssertEqual(try document.getElementById("reader-title")?.text(), expected)
        }
    }

    func testCanonicalStoredReadabilityPreservesLongPreparedHeading() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/long-reader-title"))
        let title = "日本語の長い見出しをそのまま保存して読み上げの注釈も含めないための文章です"
        let storedHTML = """
        <html><body class="readability-mode">
          <div id="reader-header"><h1 id="reader-title">\(title)</h1></div>
          <div id="reader-content"><p>本文を表示します。</p></div>
        </body></html>
        """

        let record = HistoryRecord()
        record.url = url
        let savedListTitle = try XCTUnwrap(readerArticleTitleEvidence(from: storedHTML)?.replacement(for: ""))
        XCTAssertNotEqual(savedListTitle, title)
        for recordTitle in ["", savedListTitle] {
            record.title = recordTitle
            let rebuilt = try XCTUnwrap(rebuildCanonicalStoredReadabilityHTML(
                html: storedHTML,
                contentURL: url,
                content: record
            ))
            let document = try SwiftSoup.parse(rebuilt)

            XCTAssertEqual(try document.getElementById("reader-title")?.text(), title)
        }
    }

    func testCanonicalStoredReadabilityPrefersMeaningfulRecordTitleToHTMLHeading() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/record-title-precedence"))
        let record = HistoryRecord()
        record.url = url
        record.title = "Saved record title"
        let storedHTML = """
        <html><head><title>Document title</title></head><body class="readability-mode">
          <div id="reader-header"><h1 id="reader-title">HTML heading</h1></div>
          <div id="reader-content"><p>本文を表示します。</p></div>
        </body></html>
        """

        let rebuilt = try XCTUnwrap(rebuildCanonicalStoredReadabilityHTML(
            html: storedHTML,
            contentURL: url,
            content: record
        ))
        let document = try SwiftSoup.parse(rebuilt)

        XCTAssertEqual(try document.getElementById("reader-title")?.text(), "Saved record title")
    }

    func testUnchangedSnippetTitlePreservesPreparedRubyAndLookupIdentity() throws {
        let document = try SwiftSoup.parse("""
        <html><body><h1 id="reader-title"><m-c><m-s><m-m id="native-title-word"><ruby class="mnb-gen"><m-t>学校</m-t><rt>がっこう</rt><rp>(</rp></ruby></m-m>へ行く</m-s></m-c></h1>
        <script id="mnb-segment-metadata">{"version":1}</script></body></html>
        """)
        let before = try document.outerHtml()

        XCTAssertFalse(try updateSnippetReaderTitleIfNeeded(in: document, title: "学校へ行く"))
        XCTAssertEqual(try document.outerHtml(), before)
        XCTAssertEqual(try document.getElementById("native-title-word")?.select("rt").text(), "がっこう")
    }

    func testZeroJapaneseSnippetSnapshotDistinguishesRenderMarkerAndFontGate() throws {
        let url = try XCTUnwrap(URL(string: "internal://local/snippet?key=zero-japanese"))
        let source = ReaderContentLoader.snippetHTML(fromRawText:
            "Header lifetime fixture\n\nFresh import body survives the list refresh."
        )
        let canonical = try XCTUnwrap(buildSnippetCanonicalReadabilityHTML(
            html: source, contentURL: url, fallbackTitle: "Header lifetime fixture"
        ))
        let document = try SwiftSoup.parse(canonical)
        let generation = UUID()
        markReaderRenderReady(in: document, renderGeneration: generation)
        let root = try XCTUnwrap(document.getElementsByTag("html").first())
        try root.attr("data-mnb-font-pending", "1")

        let pending = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: try document.outerHtmlUTF8())
        XCTAssertTrue(pending.parsedSuccessfully)
        XCTAssertTrue(pending.readerContentContainerPresent)
        XCTAssertTrue(pending.readerTextPresent)
        XCTAssertEqual(pending.segmentCount, 0)
        XCTAssertTrue(pending.renderReadyMarkerPresent)
        XCTAssertTrue(pending.renderGenerationPresent)
        XCTAssertTrue(pending.fontPending)
        let bodyText = try XCTUnwrap(document.getElementById("reader-content")).text()
        XCTAssertTrue(bodyText.contains("Fresh import body survives the list refresh."))

        try root.removeAttr("data-mnb-font-pending")
        let settled = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: try document.outerHtmlUTF8())
        XCTAssertFalse(settled.fontPending)
        XCTAssertTrue(settled.renderReadyMarkerPresent)
        XCTAssertTrue(settled.renderGenerationPresent)
        XCTAssertTrue(settled.readerTextPresent)

        try root.attr("data-mnb-reader-render-generation", "invalid")
        let invalidOwner = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: try document.outerHtmlUTF8())
        XCTAssertTrue(invalidOwner.renderReadyMarkerPresent)
        XCTAssertFalse(invalidOwner.renderGenerationPresent)
        try root.removeAttr("data-mnb-reader-render-generation")
        let bodyOwner = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: try document.outerHtmlUTF8())
        XCTAssertTrue(bodyOwner.renderGenerationPresent)
    }

    func testPersistedSnippetAuthorityFailureReprocessesCleanSourceThroughInjectedProcessor() async throws {
        let source = """
        <html>
          <head>
            <title>Source title</title>
            <script id="mnb-segment-metadata">stale sidecar</script>
            <meta name="mnb-segment-sidecar" content="internal://local/reader-sidecar/stale">
          </head>
          <body class="readability-mode" data-mnb-analysis-session-cache-identifier="foreign">
            <div id="reader-header"><h1 id="reader-title">Source title</h1></div>
            <div id="reader-content">
              <m-c><m-s><m-m id="old-segment"><ruby class="mnb-src">学<rt>がく</rt><rp>(</rp></ruby><m-t>校</m-t></m-m>と<ruby class="mnb-gen"><m-t>行</m-t><rt>い</rt></ruby></m-s></m-c>。
            </div>
          </body>
        </html>
        """
        let document = try SwiftSoup.parse(source)
        let snippetURL = try XCTUnwrap(URL(string: "internal://local/snippet?key=recovery"))
        let recorder = ReaderSnippetRecoveryTestRecorder()

        let recovered = try await processPersistedSnippetWithCurrentReadabilityProcessor(
            document: document,
            readabilityContent: source,
            url: snippetURL,
            tracksReadingProgress: true,
            processReadabilityContent: { content, contentURL, _, _, _, _, preprocessDoc in
                await recorder.recordProcessCall()
                let parsed = try SwiftSoup.parse(content, contentURL.absoluteString)
                return await preprocessDoc(parsed)
            },
            republishReaderModeRuntimeAuthority: { _, _, _ in
                await recorder.recordRepublishCall()
                return false
            },
            preprocessDoc: { $0 }
        )

        let republishCalls = await recorder.republishCalls
        let processCalls = await recorder.processCalls
        XCTAssertEqual(republishCalls, 1)
        XCTAssertEqual(processCalls, 1)
        XCTAssertEqual(try recovered.getElementById("reader-title")?.text(), "Source title")
        XCTAssertEqual(try recovered.getElementById("reader-content")?.text(), "学がく(校と行。")
        XCTAssertTrue(try recovered.select("ruby.mnb-src rt").count == 1)
        XCTAssertEqual(try recovered.select("ruby.mnb-src").first()?.text(), "学がく(")
        XCTAssertTrue(try recovered.select("ruby.mnb-gen").isEmpty)
        XCTAssertTrue(try recovered.select("m-m, m-t, m-s, m-c").isEmpty)
        XCTAssertTrue(try recovered.select("script#mnb-segment-metadata, meta[name=mnb-segment-sidecar]").isEmpty)
        XCTAssertFalse(try recovered.body()?.hasAttr("data-mnb-analysis-session-cache-identifier") == true)
    }

    func testPersistedSnippetRoutingDoesNotRequireRetainedInlineSidecar() {
        let content = "<body class='readability-mode'><div id='reader-content'><m-s>犬。</m-s></div></body>"
        XCTAssertTrue(hasPersistedReaderSegmentMarkup(in: content))
        XCTAssertTrue(hasPersistedReaderSegmentMarkup(in:
            "<head><meta name='mnb-segment-sidecar' content='internal://local/reader-sidecar/old'></head>" + content
        ))
        XCTAssertFalse(hasPersistedReaderSegmentMarkup(in:
            "<body class='readability-mode'><div id='reader-content'><p>犬。</p></div></body>"
        ))
    }

    func testCopiedJapaneseSnippetRequiresProcessingDespiteCanonicalReadabilityMarkup() throws {
        let text = "学校で日本語を勉強します。"
        let url = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "copied-japanese"))
        // Copying from Reader strips generated ruby before the pasteboard
        // payload is saved. Canonicalizing that snippet must not mark it as
        // already processed merely because reader-content exists.
        let copiedSources = [
            ReaderContentLoader.snippetHTMLFromPasteText(text),
            ReaderContentLoader.snippetHTML(fromHTML: "<html><body><p>\(text)</p></body></html>"),
        ]
        for source in copiedSources {
            let canonical = try XCTUnwrap(buildSnippetCanonicalReadabilityHTML(
                html: source,
                contentURL: url,
                fallbackTitle: "Copied Japanese"
            ))
            XCTAssertTrue(hasCanonicalReadabilityMarkup(in: canonical))
            XCTAssertFalse(hasPersistedReaderSegmentMarkup(in: canonical),
                "A newly imported snippet must reach native ruby/segment injection")
            let document = try SwiftSoup.parse(canonical)
            XCTAssertEqual(try document.getElementById("reader-content")?.text(), text)
            XCTAssertTrue(try document.select("m-m, m-s, m-c, m-t").isEmpty)
        }
    }

    func testAdmittedPersistedSnippetRetainsDocumentWithoutReprocessing() async throws {
        let document = try SwiftSoup.parse("<html><body>犬。</body></html>")
        let recorder = ReaderSnippetRecoveryTestRecorder()
        let result = try await processPersistedSnippetWithCurrentReadabilityProcessor(
            document: document,
            readabilityContent: "unused",
            url: try XCTUnwrap(URL(string: "internal://local/snippet?key=current")),
            tracksReadingProgress: true,
            processReadabilityContent: { _, _, _, _, _, _, _ in
                await recorder.recordProcessCall()
                return document
            },
            republishReaderModeRuntimeAuthority: { _, _, _ in true },
            preprocessDoc: { $0 }
        )
        XCTAssertTrue(result === document)
        let processCalls = await recorder.processCalls
        XCTAssertEqual(processCalls, 0)
    }

    func testFinalDocumentSnapshotReportsProcessedReaderStructure() {
        let snapshot = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: Array("""
        <html><head><script id="mnb-segment-metadata">{}</script></head><body>
        <div id="reader-content"><m-m id="segment-1">word</m-m></div>
        </body></html>
        """.utf8))

        XCTAssertTrue(snapshot.parsedSuccessfully)
        XCTAssertTrue(snapshot.readerContentContainerPresent)
        XCTAssertEqual(snapshot.segmentCount, 1)
        XCTAssertTrue(snapshot.inlineSidecarPresent)
        XCTAssertFalse(snapshot.externalSidecarDescriptorPresent)
    }

    func testFinalDocumentSnapshotReportsExternalizedProcessedSidecar() {
        let snapshot = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: Array("""
        <html><head><meta name="mnb-segment-sidecar" content="internal://local/reader-sidecar/token"></head>
        <body><div id="reader-content"><m-m id="segment-1">word</m-m></div></body></html>
        """.utf8))

        XCTAssertTrue(snapshot.parsedSuccessfully)
        XCTAssertTrue(snapshot.readerContentContainerPresent)
        XCTAssertEqual(snapshot.segmentCount, 1)
        XCTAssertFalse(snapshot.inlineSidecarPresent)
        XCTAssertTrue(snapshot.externalSidecarDescriptorPresent)
    }

    func testFinalDocumentSnapshotReportsRawSnippetWithoutSegmentation() {
        let snapshot = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: Array("""
        <html><body><p>raw snippet</p></body></html>
        """.utf8))

        XCTAssertTrue(snapshot.parsedSuccessfully)
        XCTAssertFalse(snapshot.readerContentContainerPresent)
        XCTAssertEqual(snapshot.segmentCount, 0)
        XCTAssertFalse(snapshot.inlineSidecarPresent)
        XCTAssertFalse(snapshot.externalSidecarDescriptorPresent)
    }
}
