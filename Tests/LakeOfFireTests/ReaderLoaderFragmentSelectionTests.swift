import Foundation
import XCTest
@testable import LakeOfFireContent

@MainActor
final class ReaderLoaderFragmentSelectionTests: XCTestCase {
    func testLoaderAnchorChangeKeepsSelectionAndUpdatesPublishedPageURL() async throws {
        let original = try XCTUnwrap(URL(string: "https://example.com/article"))
        let loader = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: original))
        let record = HistoryRecord()
        record.url = original
        record.title = "Article"
        record.updateCompoundKey()

        let reader = ReaderContent()
        try await reader.load(url: loader) { requested in
            XCTAssertEqual(requested, loader)
            return record
        }
        let originalSelection = reader.currentSelectionID
        XCTAssertTrue(reader.content === record)
        XCTAssertEqual(reader.pageURL, original)

        let anchorLoader = try XCTUnwrap(URL(string: loader.absoluteString + "#section"))
        try await reader.load(url: anchorLoader) { _ in
            XCTFail("Same-document anchors should not start another content lookup")
            return nil
        }

        XCTAssertEqual(reader.currentSelectionID, originalSelection)
        XCTAssertTrue(reader.content === record)
        XCTAssertEqual(reader.pageURL.absoluteString, "https://example.com/article#section")
        XCTAssertTrue(original.matchesReaderURL(anchorLoader))
        XCTAssertTrue(original.matchesReaderURL(reader.pageURL))
        XCTAssertFalse(original.matchesReaderURL(URL(string: "https://example.com/other#section")))
    }

    func testLoaderAnchorDoesNotReplacePersistedArticleFragment() throws {
        let original = try XCTUnwrap(URL(string: "https://example.com/article#original"))
        let loader = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: original))
        let anchorLoader = try XCTUnwrap(URL(string: loader.absoluteString + "#current"))

        XCTAssertEqual(
            ReaderContentLoader.backingContentURL(fromLoaderURL: anchorLoader),
            original
        )
        XCTAssertEqual(
            ReaderContentLoader.getContentURL(fromLoaderURL: anchorLoader)?.absoluteString,
            "https://example.com/article#current"
        )
    }

    func testLookalikeSnippetRouteCannotInheritStoredSnippetIdentity() throws {
        let snippet = try XCTUnwrap(URL(string: "internal://local/snippet?key=article%252Fone"))
        let wrapper = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: snippet))
        let lookalike = try XCTUnwrap(URL(string:
            "internal://local/snippet-other?key=article%252Fone"))
        let fragmentOnly = try XCTUnwrap(URL(string:
            "internal://local/snippet#key=article%252Fone"))

        XCTAssertTrue(snippet.matchesReaderURL(wrapper))
        XCTAssertFalse(snippet.matchesReaderURL(lookalike))
        XCTAssertFalse(snippet.matchesReaderURL(fragmentOnly))
    }

    func testPasteboardHTMLGeneratorPreservesJapaneseIndentBreaksAndMarkdown() {
        let input = """
        # Title & <Tag>

        First line
        　Indented Japanese paragraph with **bold**, *italic*, and `code`.

        - Item [link](https://example.com)
        - Second item
        """
        let html = PasteboardHTMLGenerator.generateHTML(from: input)
        XCTAssertTrue(html.contains("<h1>Title &amp; &lt;Tag&gt;</h1>"))
        XCTAssertTrue(html.contains("First line<br/><br/>　Indented Japanese paragraph"))
        XCTAssertTrue(html.contains("<strong>bold</strong>"))
        XCTAssertTrue(html.contains("<em>italic</em>"))
        XCTAssertTrue(html.contains("<code>code</code>"))
        XCTAssertTrue(html.contains("<ul>"))
        XCTAssertTrue(html.contains("<a href=\"https://example.com\">link</a>"))
    }

    func testPasteboardHTMLGeneratorRejectsUnsafeURLSchemes() {
        let input = """
        [js](javascript:alert(1))
        [JS](JaVaScRiPt:alert(1))
        [tab](java\tscript:alert(1))
        [vb](vbscript:msgbox(1))
        [data](data:text/html,<script>alert(1)</script>)
        ![badimg](javascript:alert(1))
        ![dataimg](data:image/svg+xml,<svg onload=alert(1)>)
        ![mailtoimg](mailto:user@example.com)
        [ok-mail](mailto:user@example.com)
        [ok-rel](/articles/kanji:1)
        [ok-wiki](https://en.wikipedia.org/wiki/Kanji_(disambiguation) "Wiki")
        """
        let html = PasteboardHTMLGenerator.generateHTML(from: input)
        XCTAssertFalse(html.contains("href=\"javascript:"))
        XCTAssertFalse(html.contains("href=\"JaVaScRiPt:"))
        XCTAssertFalse(html.contains("href=\"vbscript:"))
        XCTAssertFalse(html.contains("href=\"data:"))
        XCTAssertFalse(html.contains("<img"))
        XCTAssertTrue(html.contains("<a href=\"mailto:user@example.com\">ok-mail</a>"))
        XCTAssertTrue(html.contains("<a href=\"/articles/kanji:1\">ok-rel</a>"))
        XCTAssertTrue(html.contains("<a href=\"https://en.wikipedia.org/wiki/Kanji_(disambiguation)\">ok-wiki</a>"))
    }

    func testPasteboardPreservesLiteralBackslashesAtLineAndParagraphEnds() {
        let html = PasteboardHTMLGenerator.generateHTML(from: "one\\\\\ntwo\\\nthree\\\n\nfour\\")
        XCTAssertEqual(html, "<p>one\\\ntwo<br/>three\\</p>\n<p>four\\</p>\n")
    }

    func testPasteboardEscapesHTMLDelimitersWithCombiningMarks() {
        let mark = "\u{0301}"
        let html = PasteboardHTMLGenerator.generateHTML(
            from: "<\(mark)&\(mark) ![冠\"\(mark)](https://example.org) [text](custom:\(mark)name)"
        )
        XCTAssertTrue(html.contains("&lt;\(mark)&amp;\(mark)"))
        XCTAssertTrue(html.contains("alt=\"冠&quot;\(mark)\""))
        XCTAssertFalse(html.contains("<a "))
    }

    func testPasteboardHTMLGeneratorInlineAndBlockEdgeCases() {
        let input = """
        ## Heading Two

        snake_case_identifier and foo__bar__baz and 2 * 3 * 4 and ***both*** and \\*literal\\* and *unclosed
            Four-space indented line
        Hard break line  
        Backslash break\\
        Next line with ``code ` tick``

        > Quoted line
        >
        > Second quoted paragraph

        1. First
        2. Second

        ---

        ````
        ```
        <raw>&"code"
        ```
        ````
        """
        let html = PasteboardHTMLGenerator.generateHTML(from: input)
        XCTAssertTrue(html.contains("<h2>Heading Two</h2>"))
        XCTAssertTrue(html.contains("snake_case_identifier"))
        XCTAssertFalse(html.contains("<em>case</em>"))
        XCTAssertTrue(html.contains("foo__bar__baz"))
        XCTAssertFalse(html.contains("<strong>bar</strong>"))
        XCTAssertTrue(html.contains("2 * 3 * 4"))
        XCTAssertTrue(html.contains("<strong><em>both</em></strong>"))
        XCTAssertTrue(html.contains("*literal*"))
        XCTAssertTrue(html.contains("*unclosed<br/><br/>    Four-space indented line"))
        XCTAssertTrue(html.contains("Hard break line<br/>Backslash break<br/>Next line with <code>code ` tick</code>"))
        XCTAssertTrue(html.contains("<blockquote>"))
        XCTAssertTrue(html.contains("<ol>"))
        XCTAssertTrue(html.contains("<hr/>"))
        XCTAssertTrue(html.contains("<pre><code>```\n&lt;raw&gt;&amp;\"code\"\n```</code></pre>"))
    }

    func testPasteboardRetainsOrderedListStartAndSeparatesThematicBreaks() {
        let html = PasteboardHTMLGenerator.generateHTML(from: "7. 七\n8. 八\n- 次\n- - -\n1234567890. 番号")
        XCTAssertEqual(html, """
        <ol start="7">
        <li>七</li>
        <li>八</li>
        </ol>
        <ul>
        <li>次</li>
        </ul>
        <hr/>
        <p>1234567890. 番号</p>

        """)
    }

    func testPasteboardCodeSpansProtectSurroundingLinksAndEmphasis() {
        let html = PasteboardHTMLGenerator.generateHTML(
            from: "**使い方 `x**y` 例** [`]` と `[`](guide) ~~`a~~b`~~"
        )
        XCTAssertEqual(html, """
        <p><strong>使い方 <code>x**y</code> 例</strong> <a href="guide"><code>]</code> と <code>[</code></a> <del><code>a~~b</code></del></p>

        """)
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: "\\``例` ``x`y`` `a\\`"),
            "<p>`<code>例</code> <code>x`y</code> <code>a\\</code></p>\n"
        )
    }

    func testPasteboardBacktickInLinkTitleDoesNotConsumeFollowingCode() {
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: #"[doc](guide "Use `") then `x`"#),
            "<p><a href=\"guide\">doc</a> then <code>x</code></p>\n"
        )
    }

    func testPasteboardKeepsUnmatchedBacktickRunsOfDifferentLengthsLiteral() {
        let text = (1...500).map { "a" + String(repeating: "`", count: $0) }.joined()
        XCTAssertEqual(PasteboardHTMLGenerator.generateHTML(from: text), "<p>\(text)</p>\n")
    }

    func testPasteboardHTMLGeneratorHandlesManyUnclosedDelimitersWithoutQuadraticBlowup() {
        // Inner valid link after an unclosed outer `[` must still resolve.
        let nested = "[[inner](https://example.com)"
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: nested),
            "<p>[<a href=\"https://example.com\">inner</a></p>\n"
        )

        // Repeated unclosed emphasis, strike, backticks, and brackets must finish quickly.
        let unclosedEmphasis = String(repeating: "*a ", count: 10_000)
        let unclosedBrackets = String(repeating: "[", count: 10_000)
        let unclosedLinkParens = String(repeating: "[a](", count: 5_000)
        let unclosedStrikethrough = String(repeating: "~~a ", count: 5_000)
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: unclosedEmphasis),
            "<p>\(unclosedEmphasis)</p>\n"
        )
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: unclosedBrackets),
            "<p>\(unclosedBrackets)</p>\n"
        )
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: unclosedLinkParens),
            "<p>\(unclosedLinkParens)</p>\n"
        )
        XCTAssertEqual(
            PasteboardHTMLGenerator.generateHTML(from: unclosedStrikethrough),
            "<p>\(unclosedStrikethrough)</p>\n"
        )
    }
}
