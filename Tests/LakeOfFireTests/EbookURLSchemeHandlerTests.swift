import XCTest
import JavaScriptCore
import WebKit
import ZIPFoundation
import SwiftSoup
@testable import LakeOfFireContent
@_spi(ReaderProcessing) @_spi(TestSupport) @testable import LakeOfFireReader

private actor EbookTestGate {
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var isWaiting = false

    func waitUntilReleased() async {
        isWaiting = true
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func isWaitingForRelease() -> Bool {
        isWaiting
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor EbookTestInvocationCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}

private func ebookTestPayload(
    _ documentHTML: String,
    sidecar: String = "",
    isAuthoritativelyProcessed: Bool = false
) -> EbookProcessedSectionPayload {
    let document = Data(documentHTML.utf8)
    let sidecarData = Data(sidecar.utf8)
    return isAuthoritativelyProcessed
        ? .successfulReaderProcessing(documentHTML: document, segmentSidecar: sidecarData)
        : EbookProcessedSectionPayload(documentHTML: document, segmentSidecar: sidecarData)
}

private func ebookIndexedSidecarPayload(_ index: Int) -> EbookProcessedSectionPayload {
    EbookProcessedSectionPayload.successfulReaderProcessing(
        documentHTML: Data("<m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">\(index)</m-m></m-s></m-c>".utf8),
        segmentSidecar: Data("""
        {"v":\(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h\(index)"],"x":["\(index)"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}
        """.utf8)
    )
}

private let ebookTestProcessingVariant = EbookProcessingVariant(
    availableDictionaryIDs: ["jmdict"],
    includeJLPTClasses: false,
    romajiModeEnabled: false
)

final class EbookURLSchemeHandlerTests: XCTestCase {
    private func currentSchemaPayload(tuple: [Any], version: Int = ReaderCompactSegmentSidecarSchema.currentVersion) throws -> EbookProcessedSectionPayload {
        let html = Data("<m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">本文</m-m></m-s></m-c>".utf8)
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": version,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h"], "x": ["本文", " 本文 "], "sid": ["s"], "pid": ["p"],
                "res": [[String: Any]()],
            ] as [String: Any],
            "s": [tuple],
        ])
        return EbookReaderProcessingCompletionProof.forTesting(
            sourceHTML: String(decoding: html, as: UTF8.self)
        ).complete(documentHTML: html, segmentSidecar: sidecar)
    }

    private var currentSchemaBaseTuple: [Any] {
        ["!m", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0]
    }

    @MainActor
    func testInitialPaintRejectsInvalidationBeforeAndDuringDecoration() async throws {
        let url = try XCTUnwrap(URL(string: "ebook://ebook/load/book.epub"))
        let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 1])
        @MainActor final class Guard {
            var current = false
            var calls = 0
        }
        let state = Guard()
        var presentation = EbookSectionPresentation(revision: "one", bodyAttributes: [:], bodyStyleProperties: [:])
        presentation.initialPaintIsCurrent = { state.current }
        for current in [false, true] {
            state.current = current
            let result = await EbookResponseTrackingContext.decorate(
                payload: payload, contentURL: url, section: "chapter", presentation: presentation
            ) { _, _, _, _ in
                await MainActor.run {
                    state.calls += 1
                    state.current = false
                }
                return Data("stale".utf8)
            }
            XCTAssertEqual(result, payload.documentHTML)
            XCTAssertEqual(state.calls, current ? 1 : 0)
        }
    }

    func testInitialPaintUsesOnlyThisResponsesAuthoritativeSidecar() async throws {
        let url = try XCTUnwrap(URL(string: "ebook://ebook/load/book.epub"))
        let first = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 1])
        let second = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [0, 1])
        XCTAssertNotEqual(first.segmentSidecar, second.segmentSidecar)
        let fallback = EbookProcessedSectionPayload(
            documentHTML: first.documentHTML, segmentSidecar: first.segmentSidecar
        )
        @Sendable func decorate(_ payload: EbookProcessedSectionPayload) async -> Data {
            await EbookResponseTrackingContext.decorate(
                payload: payload, contentURL: url, section: "chapter.xhtml",
                presentation: nil
            ) { _, _, _, _ in
                await Task.yield()
                return EbookResponseTrackingContext.segmentSidecar ?? Data()
            }
        }
        async let a = decorate(first)
        async let b = decorate(second)
        let results = await (a, b, decorate(fallback))
        XCTAssertEqual(results.0, first.segmentSidecar)
        XCTAssertEqual(results.1, second.segmentSidecar)
        XCTAssertEqual(results.2, first.documentHTML)
        XCTAssertNil(EbookResponseTrackingContext.segmentSidecar)
    }

    func testCurrentSchemaSidecarAcceptsScopeTextAndOptionalResolution() throws {
        let suffixes: [[Any]] = [[NSNull(), 1], [0, 1], [0, NSNull()], [NSNull(), NSNull()]]
        for suffix in suffixes {
            let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + suffix)
            XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
            let encoded = encodedEbookProcessedSectionCacheValue(payload)
            let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(encoded))
            XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
            XCTAssertEqual(restored.segmentSidecar, payload.segmentSidecar)
        }
    }

    func testCurrentSchemaSidecarAcceptsShorterTuplesWithoutScopeText() throws {
        let suffixes: [[Any]] = [[], [0]]
        for suffix in suffixes {
            let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + suffix)
            XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
            let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(
                encodedEbookProcessedSectionCacheValue(payload)))
            XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
        }
    }

    func testCurrentSchemaSidecarRejectsInvalidScopeTextReferences() throws {
        let references: [Any] = [true, 0.5, -1, "0", 2, [String: Any]()]
        for reference in references {
            let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), reference])
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
            let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(
                encodedEbookProcessedSectionCacheValue(payload)))
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
        }
    }

    func testCurrentSchemaSidecarPreservesResolutionBoundsAndTupleLength() throws {
        let references: [Any] = [true, 0.5, -1, "0", 1]
        for reference in references {
            let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [reference, 1])
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
        }
        let nullResolutionOnly = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull()])
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(nullResolutionOnly))
        let extraField = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 1, 1, NSNull()])
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(extraField))
    }

    func testCurrentSidecarPreservesCompleteParagraphTextAndRejectsInvalidReferences() throws {
        let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 0, 1])
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
        let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(
            encodedEbookProcessedSectionCacheValue(payload)))
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
        XCTAssertEqual(restored.segmentSidecar, payload.segmentSidecar)
        let absent = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 0, NSNull()])
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(absent))
        let invalidReferences: [Any] = [true, 0.5, -1, "0", 2]
        for reference in invalidReferences {
            let invalid = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 0, reference])
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(invalid))
        }
        let prior = try currentSchemaPayload(tuple: currentSchemaBaseTuple + [NSNull(), 1], version: 13)
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(prior))
    }

    func testPriorSchema12SidecarCannotClaimCurrentProcessingAuthority() throws {
        let suffixes: [[Any]] = [[], [NSNull(), 1]]
        for suffix in suffixes {
            let payload = try currentSchemaPayload(tuple: currentSchemaBaseTuple + suffix, version: 12)
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
            let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(
                encodedEbookProcessedSectionCacheValue(payload)))
            XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
        }
    }

    func testEbookEndpointSourceRequiresTheRequestMainDocumentPackage() throws {
        let manager = ReaderFileManager()
        let bookURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/one.epub"))
        let otherBookURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/two.epub"))

        var request = URLRequest(
            url: URL(string: "ebook://ebook/entries?sourceURL=\(bookURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!
        )
        request.mainDocumentURL = bookURL
        request.setValue(bookURL.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")
        XCTAssertEqual(
            ebookAuthorizedMainDocumentURL(for: request, readerFileManager: manager),
            bookURL
        )

        request.setValue(otherBookURL.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")
        XCTAssertNil(ebookAuthorizedMainDocumentURL(for: request, readerFileManager: manager))

        request.setValue(bookURL.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")
        request.mainDocumentURL = otherBookURL
        XCTAssertNil(ebookAuthorizedMainDocumentURL(for: request, readerFileManager: manager))
    }

    func testEbookEndpointSourceCanonicalizesQueryAndFragmentBeforeComparing() throws {
        let manager = ReaderFileManager()
        let sourceURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/one.epub"))
        let sourceWithDecorations = try XCTUnwrap(
            URL(string: "ebook://ebook/load/local/Books/one.epub?subpath=OPS/chapter.xhtml#section")
        )
        var request = URLRequest(url: URL(string: "ebook://ebook/entries")!)
        request.mainDocumentURL = sourceURL
        request.setValue(sourceWithDecorations.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")

        XCTAssertEqual(
            ebookAuthorizedMainDocumentURL(for: request, readerFileManager: manager),
            sourceURL
        )
    }

    func testEbookEndpointRejectsMalformedRawSourceEscapes() throws {
        XCTAssertFalse(ebookURLStringHasValidPercentEncoding("ebook://ebook/load/local/bad%ZZ.epub"))
        XCTAssertFalse(ebookURLStringHasValidPercentEncoding("ebook://ebook/load/local/bad%2.epub"))
        XCTAssertTrue(ebookURLStringHasValidPercentEncoding("ebook://ebook/load/local/100%25.epub"))
    }

    func testEbookEndpointAuthorizesProcessedSectionSubresourcesAgainstActivePackage() throws {
        let manager = ReaderFileManager()
        let bookURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/one.epub"))
        let otherBookURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/two.epub"))
        let encodedSource = bookURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let processedSectionURL = try XCTUnwrap(
            URL(string: "ebook://ebook/processed-section?sourceURL=\(encodedSource)&subpath=OPS/chapter.xhtml")
        )
        var request = URLRequest(url: URL(string: "ebook://ebook/entry-source/token/OPS/image.png")!)
        request.mainDocumentURL = processedSectionURL

        XCTAssertEqual(
            ebookAuthorizedMainDocumentURL(
                for: request,
                activePackageURL: bookURL,
                readerFileManager: manager
            ),
            bookURL
        )
        XCTAssertNil(
            ebookAuthorizedMainDocumentURL(
                for: request,
                activePackageURL: otherBookURL,
                readerFileManager: manager
            )
        )
    }

    func testExternalizingCanonicalSidecarKeepsAggregateAndPublishesRawJSON() throws {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let aggregateJSON = #"{"c":0,"j":[],"n":[],"k":[],"sid":[]}"#
        let html = """
        <html><head><title>Test</title></head><body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script id="mnb-segment-metadata-aggregate" type="application/json" data-mnb-seg-meta-aggregate="true">\(aggregateJSON)</script>
        <script id="mnb-segment-metadata" type="application/json" data-mnb-seg-meta="true">\(canonicalJSON)</script>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .ebook
        )
        let output = String(decoding: result.documentHTML, as: UTF8.self)

        XCTAssertFalse(output.contains("id=\"mnb-segment-metadata\""))
        XCTAssertTrue(output.contains("id=\"mnb-segment-metadata-aggregate\""))
        XCTAssertTrue(output.contains("meta name=\"mnb-segment-sidecar\""))
        XCTAssertTrue(output.contains("ebook://ebook/processed-section-sidecar/"))
        XCTAssertLessThan(
            try XCTUnwrap(output.range(of: "meta name=\"mnb-segment-sidecar\"")?.lowerBound),
            try XCTUnwrap(output.range(of: "</head>")?.lowerBound)
        )
        XCTAssertEqual(result.canonicalSidecarByteCount, canonicalJSON.utf8.count)
        let endpointURL = try XCTUnwrap(result.endpointURL)
        let token = try XCTUnwrap(URL(string: endpointURL)?.lastPathComponent)
        let stored = try XCTUnwrap(ReaderExternalSegmentSidecarStore.shared.entry(for: token))
        XCTAssertEqual(String(decoding: stored.data, as: UTF8.self), canonicalJSON)
        XCTAssertEqual(stored.signature, result.signature)
    }

    func testExternalizingCanonicalSidecarIgnoresIdentifierTextInsideEarlierScript() throws {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let html = """
        <html><head></head><body>
        <script>window.decoy = 'id="mnb-segment-metadata"';</script>
        <m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script type="application/json" data-mnb-seg-meta="true" id="mnb-segment-metadata">
        \(canonicalJSON)
        </script>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .ebook
        )
        let output = String(decoding: result.documentHTML, as: UTF8.self)

        XCTAssertTrue(output.contains("window.decoy"))
        XCTAssertFalse(output.contains("data-mnb-seg-meta"))
        let endpoint = try XCTUnwrap(result.endpointURL.flatMap(URL.init(string:)))
        let served = try XCTUnwrap(
            readerExternalSegmentSidecarResponse(for: endpoint, scheme: .ebook)
        )
        XCTAssertEqual(
            String(decoding: served.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            canonicalJSON
        )
    }

    func testExternalizingCanonicalSidecarIgnoresCommentedScriptDecoy() throws {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let html = """
        <html><head></head><body>
        <!-- <script id="mnb-segment-metadata">{"decoy":true}</script> -->
        <m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <SCRIPT type="application/json" data-note="2 > 1" ID="mnb-segment-metadata">
        \(canonicalJSON)
        </SCRIPT>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .ebook
        )
        let output = String(decoding: result.documentHTML, as: UTF8.self)

        XCTAssertTrue(output.contains("{\"decoy\":true}"))
        XCTAssertFalse(output.contains("data-note=\"2 > 1\""))
        let endpoint = try XCTUnwrap(result.endpointURL.flatMap(URL.init(string:)))
        let served = try XCTUnwrap(
            readerExternalSegmentSidecarResponse(for: endpoint, scheme: .ebook)
        )
        XCTAssertEqual(
            String(decoding: served.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            canonicalJSON
        )
    }

    func testExternalizingCanonicalSidecarRejectsMultipleCanonicalOwners() {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let html = """
        <html><body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script id="mnb-segment-metadata">\(canonicalJSON)</script>
        <script id="mnb-segment-metadata">\(canonicalJSON)</script>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .ebook
        )

        XCTAssertEqual(result.documentHTML, Data(html.utf8))
        XCTAssertEqual(result.canonicalSidecarByteCount, 0)
        XCTAssertNil(result.endpointURL)
    }

    func testExternalizingCanonicalSidecarHandlesUppercaseHeadAndPreservesDoctype() {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let uppercaseHTML = """
        <!DOCTYPE html><HTML><HEAD><TITLE>T</TITLE></HEAD><BODY><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c><script id="mnb-segment-metadata">\(canonicalJSON)</script></BODY></HTML>
        """
        let upperResult = externalizingCanonicalReaderSegmentSidecar(in: Array(uppercaseHTML.utf8), scheme: .ebook)
        let upperOutput = String(decoding: upperResult.documentHTML, as: UTF8.self)
        XCTAssertTrue(upperOutput.hasPrefix("<!DOCTYPE html>"), upperOutput)
        XCTAssertTrue(upperOutput.contains(#"<meta name="mnb-segment-sidecar""#), upperOutput)
        if let metaRange = upperOutput.range(of: #"<meta name="mnb-segment-sidecar""#),
           let closeHeadRange = upperOutput.range(of: "</HEAD>") {
            XCTAssertLessThan(metaRange.lowerBound, closeHeadRange.lowerBound)
        } else {
            XCTFail("Expected meta tag before </HEAD>: \(upperOutput)")
        }

        let headlessHTML = """
        <!DOCTYPE html><p><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c><script id="mnb-segment-metadata">\(canonicalJSON)</script></p>
        """
        let headlessResult = externalizingCanonicalReaderSegmentSidecar(in: Array(headlessHTML.utf8), scheme: .ebook)
        let headlessOutput = String(decoding: headlessResult.documentHTML, as: UTF8.self)
        XCTAssertTrue(headlessOutput.hasPrefix("<!DOCTYPE html><meta name=\"mnb-segment-sidecar\""), headlessOutput)
    }

    func testExternalSidecarDescriptorSkipsTagTextInHeadAttributesAndRawText() throws {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let description = "About the <body> element and </head>"
        let html = """
        <!DOCTYPE html><html><head><!-- </head><body> -->
        <title>Tags like <body> and </head></title>
        <style>/* </head><body> */</style>
        <meta name="description" content="\(description)">
        </head><body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script id="mnb-segment-metadata" type="application/json">\(canonicalJSON)</script>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(in: Array(html.utf8), scheme: .ebook)
        let document = try SwiftSoup.parse(String(decoding: result.documentHTML, as: UTF8.self))
        let head = try XCTUnwrap(document.head())
        let descriptionMeta = try XCTUnwrap(try head.select("meta[name=description]").first())
        XCTAssertEqual(try descriptionMeta.attr("content"), description)
        let descriptor = try XCTUnwrap(try head.select("meta[name=mnb-segment-sidecar]").first())
        let endpoint = try XCTUnwrap(URL(string: try descriptor.attr("content")))
        let served = try XCTUnwrap(readerExternalSegmentSidecarResponse(for: endpoint, scheme: .ebook))
        XCTAssertEqual(served.data, Data(canonicalJSON.utf8))
        XCTAssertNil(try document.getElementById("mnb-segment-metadata"))
    }

    func testExternalSidecarRetainsInlineMetadataWhenHeadTagIsMalformed() throws {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let html = """
        <html><head><meta name="description" content=about<body></head>
        <body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script id="mnb-segment-metadata" type="application/json">\(canonicalJSON)</script>
        </body></html>
        """

        let result = externalizingCanonicalReaderSegmentSidecar(in: Array(html.utf8), scheme: .ebook)
        XCTAssertEqual(result.documentHTML, Data(html.utf8))
        XCTAssertNil(result.endpointURL)
        let document = try SwiftSoup.parse(String(decoding: result.documentHTML, as: UTF8.self))
        XCTAssertNotNil(try document.getElementById("mnb-segment-metadata"))
    }

    func testExternalSidecarIdentityIsDeterministicAndCacheable() throws {
        let payload = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data("<html><head></head><body><m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">本文</m-m></m-s></m-c></body></html>".utf8),
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )

        let first = publishingCanonicalReaderSegmentSidecar(payload, scheme: .ebook)
        let second = publishingCanonicalReaderSegmentSidecar(payload, scheme: .ebook)

        XCTAssertEqual(first.endpointURL, second.endpointURL)
        XCTAssertEqual(first.signature, second.signature)
        let responseDocument = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            first.documentHTML,
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            additionalHeadMarkup: first.headDescriptor
        ), as: UTF8.self)
        XCTAssertTrue(responseDocument.contains("<head><base href="))
        XCTAssertTrue(responseDocument.contains("<meta name=\"mnb-segment-sidecar\""))
        let endpoint = try XCTUnwrap(first.endpointURL.flatMap(URL.init(string:)))
        let served = try XCTUnwrap(readerExternalSegmentSidecarResponse(for: endpoint, scheme: .ebook))
        XCTAssertEqual(served.data, payload.segmentSidecar)
        XCTAssertEqual(served.response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    }

    func testExternalSidecarRequestRequiresCanonicalURLIdentity() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-identity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ReaderExternalSegmentSidecarStore(directoryURL: directoryURL)
        let stored = try XCTUnwrap(store.insert(Data("sidecar".utf8)))
        let token = stored.token

        let endpoints: [(
            scheme: ReaderExternalSegmentSidecarScheme,
            valid: String,
            equivalent: [String],
            invalid: [String]
        )] = [
            (
                .ebook,
                "ebook://ebook/processed-section-sidecar/\(token)",
                [
                    "EBOOK://ebook/processed-section-sidecar/\(token)",
                    "ebook://EBOOK/processed-section-sidecar/\(token)",
                ],
                [
                    "internal://ebook/processed-section-sidecar/\(token)",
                    "ebook://other/processed-section-sidecar/\(token)",
                    "ebook://ebook/processed-section-sidecar/\(token)/extra",
                    "ebook://ebook/processed-section-sidecar/\(token)?query=1",
                    "ebook://ebook/processed-section-sidecar/\(token)#fragment",
                    "ebook://user@ebook/processed-section-sidecar/\(token)",
                    "ebook://ebook:81/processed-section-sidecar/\(token)",
                    "ebook://ebook/processed-section-sidecar/\(token.uppercased())",
                ]
            ),
            (
                .internalReader,
                "internal://local/reader-sidecar/\(token)",
                [
                    "INTERNAL://local/reader-sidecar/\(token)",
                    "internal://LOCAL/reader-sidecar/\(token)",
                ],
                [
                    "ebook://local/reader-sidecar/\(token)",
                    "internal://other/reader-sidecar/\(token)",
                    "internal://local/reader-sidecar/\(token)/extra",
                    "internal://local/reader-sidecar/\(token)?query=1",
                    "internal://local/reader-sidecar/\(token)#fragment",
                    "internal://user@local/reader-sidecar/\(token)",
                    "internal://local:81/reader-sidecar/\(token)",
                    "internal://local/reader-sidecar/\(token.uppercased())",
                ]
            ),
        ]
        for endpoint in endpoints {
            let validURL = try XCTUnwrap(URL(string: endpoint.valid))
            XCTAssertEqual(
                readerExternalSegmentSidecarResponse(
                    for: validURL,
                    scheme: endpoint.scheme,
                    store: store
                )?.data,
                Data("sidecar".utf8),
                endpoint.valid
            )
            for equivalentURLString in endpoint.equivalent {
                let equivalentURL = try XCTUnwrap(URL(string: equivalentURLString))
                XCTAssertEqual(
                    readerExternalSegmentSidecarResponse(
                        for: equivalentURL,
                        scheme: endpoint.scheme,
                        store: store
                    )?.data,
                    Data("sidecar".utf8),
                    equivalentURLString
                )
            }
            for rejectedURLString in endpoint.invalid {
                let rejectedURL = try XCTUnwrap(URL(string: rejectedURLString))
                XCTAssertNil(
                    readerExternalSegmentSidecarResponse(
                        for: rejectedURL,
                        scheme: endpoint.scheme,
                        store: store
                    ),
                    rejectedURLString
                )
            }
        }
    }

    func testPublishedSidecarRemainsAvailableForDocumentLifetime() throws {
        let firstPayload = ebookIndexedSidecarPayload(0)
        let first = publishingCanonicalReaderSegmentSidecar(firstPayload, scheme: .ebook)
        let firstEndpoint = try XCTUnwrap(first.endpointURL.flatMap(URL.init(string:)))

        // This exceeded the former entry limit and evicted an otherwise valid
        // sidecar URL retained by the first document.
        for index in 1...40 {
            _ = publishingCanonicalReaderSegmentSidecar(
                ebookIndexedSidecarPayload(index),
                scheme: .ebook
            )
        }

        let served = try XCTUnwrap(
            readerExternalSegmentSidecarResponse(for: firstEndpoint, scheme: .ebook)
        )
        XCTAssertEqual(served.data, firstPayload.segmentSidecar)
    }

    func testEvictedSidecarRegeneratesFromContentAddressedStorageAcrossStoreInstances() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let firstStore = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 1,
            countLimit: 1
        )
        let firstPayload = ebookIndexedSidecarPayload(0)
        let first = publishingCanonicalReaderSegmentSidecar(
            firstPayload,
            scheme: .ebook,
            store: firstStore
        )
        let endpoint = try XCTUnwrap(first.endpointURL.flatMap(URL.init(string:)))

        _ = publishingCanonicalReaderSegmentSidecar(
            ebookIndexedSidecarPayload(1),
            scheme: .ebook,
            store: firstStore
        )
        XCTAssertEqual(
            readerExternalSegmentSidecarResponse(
                for: endpoint,
                scheme: .ebook,
                store: firstStore
            )?.data,
            firstPayload.segmentSidecar
        )

        let restartedStore = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 1,
            countLimit: 1
        )
        XCTAssertEqual(
            readerExternalSegmentSidecarResponse(
                for: endpoint,
                scheme: .ebook,
                store: restartedStore
            )?.data,
            firstPayload.segmentSidecar
        )
    }

    func testSidecarStorePrunesOldDiskEntriesButKeepsRecentRestartData() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let old = String(repeating: "a", count: 64)
        let recent = String(repeating: "b", count: 64)
        let oldURL = directoryURL.appendingPathComponent(old)
        let recentURL = directoryURL.appendingPathComponent(recent)
        try Data("old".utf8).write(to: oldURL)
        try Data("recent".utf8).write(to: recentURL)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-1_000)],
            ofItemAtPath: oldURL.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: now],
            ofItemAtPath: recentURL.path
        )

        _ = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            diskByteLimit: 1_024,
            diskCountLimit: 10,
            maximumDiskAge: 100,
            now: now
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentURL.path))
    }

    func testSidecarStoreRequiresDurablePublicationAndFallsBackInline() throws {
        let parentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parentURL) }
        let unusableDirectoryURL = parentURL.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: unusableDirectoryURL)
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: unusableDirectoryURL,
            totalByteLimit: 4,
            countLimit: 1,
            diskByteLimit: 1024,
            diskCountLimit: 2
        )

        XCTAssertNil(store.insert(Data("aaaa".utf8)))
        XCTAssertEqual(store.memoryUsageForTesting().count, 0)
        XCTAssertEqual(store.diskUsageForTesting().count, 0)
        let payload = ebookIndexedSidecarPayload(1)
        let publication = publishingCanonicalReaderSegmentSidecar(payload, scheme: .ebook, store: store)
        XCTAssertNil(publication.endpointURL)
        XCTAssertNil(publication.signature)
        let inline = try XCTUnwrap(publication.headDescriptor)
        XCTAssertTrue(String(decoding: inline, as: UTF8.self).contains("mnb-segment-metadata"))
        XCTAssertNotNil(inline.range(of: payload.segmentSidecar))
    }

    func testSidecarPublicationProtectsOutstandingDescriptorsUntilLeaseExpires() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: directory, totalByteLimit: 1, diskByteLimit: 12, diskCountLimit: 2
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = Data("aaaaaa".utf8), b = Data("bbbbbb".utf8), c = Data("cccccc".utf8)
        let first = try XCTUnwrap(store.insert(a))
        let second = try XCTUnwrap(store.insert(b))
        XCTAssertNil(store.insert(c))
        XCTAssertEqual(store.entry(for: first.token)?.data, a)
        XCTAssertEqual(store.entry(for: second.token)?.data, b)
        let expired = directory.appendingPathComponent(first.token)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                              ofItemAtPath: expired.path)
        let third = try XCTUnwrap(store.insert(c))
        XCTAssertNil(store.entry(for: first.token))
        XCTAssertEqual(store.entry(for: second.token)?.data, b)
        XCTAssertEqual(store.entry(for: third.token)?.data, c)
    }

    func testSidecarStorePrunesDuringLongLivedInsertSequenceWithoutDeletingCurrentFile() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-long-lived-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 1,
            countLimit: 1,
            diskByteLimit: 12,
            diskCountLimit: 2,
            descriptorLeaseDuration: 0
        )

        _ = try XCTUnwrap(store.insert(Data("aaaaaa".utf8)))
        _ = try XCTUnwrap(store.insert(Data("bbbbbb".utf8)))
        let current = try XCTUnwrap(store.insert(Data("cccccc".utf8)))
        let diskUsage = store.diskUsageForTesting()

        XCTAssertLessThanOrEqual(store.memoryUsageForTesting().byteCount, 1)
        XCTAssertLessThanOrEqual(diskUsage.byteCount, 12)
        XCTAssertLessThanOrEqual(diskUsage.count, 2)
        XCTAssertEqual(store.entry(for: current.token)?.data, Data("cccccc".utf8))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directoryURL.appendingPathComponent(current.token).path
        ))
    }

    func testSidecarStoreRejectsNewDiskEntriesWhileRecentDescriptorsAreLeased() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-leased-budget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 1,
            countLimit: 1,
            diskByteLimit: 12,
            diskCountLimit: 2
        )

        let first = try XCTUnwrap(store.insert(Data("aaaaaa".utf8)))
        let second = try XCTUnwrap(store.insert(Data("bbbbbb".utf8)))
        XCTAssertNil(store.insert(Data("cccccc".utf8)))

        let diskUsage = store.diskUsageForTesting()
        XCTAssertEqual(diskUsage.byteCount, 12)
        XCTAssertEqual(diskUsage.count, 2)
        XCTAssertEqual(store.memoryUsageForTesting().byteCount, 0)
        XCTAssertEqual(store.memoryUsageForTesting().count, 0)

        let restartedStore = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 1,
            countLimit: 1,
            diskByteLimit: 12,
            diskCountLimit: 2
        )
        XCTAssertEqual(restartedStore.entry(for: first.token)?.data, Data("aaaaaa".utf8))
        XCTAssertEqual(restartedStore.entry(for: second.token)?.data, Data("bbbbbb".utf8))
        XCTAssertEqual(restartedStore.diskUsageForTesting().byteCount, 12)
        XCTAssertEqual(restartedStore.diskUsageForTesting().count, 2)
        XCTAssertEqual(restartedStore.memoryUsageForTesting().byteCount, 0)
        XCTAssertEqual(restartedStore.memoryUsageForTesting().count, 0)
    }

    func testSidecarStoreRejectsEntryThatCannotFitEitherTierWithoutPublishingURL() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manabi-sidecar-oversized-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: directoryURL,
            totalByteLimit: 3,
            countLimit: 1,
            diskByteLimit: 3,
            diskCountLimit: 1
        )

        XCTAssertNil(store.insert(Data("oversized".utf8)))
        XCTAssertEqual(store.memoryUsageForTesting().byteCount, 0)
        XCTAssertEqual(store.diskUsageForTesting().byteCount, 0)
        let payload = ebookIndexedSidecarPayload(99)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
        XCTAssertTrue(
            String(decoding: payload.documentHTML, as: UTF8.self).contains("<m-m id=\"m\">99</m-m>")
        )
        let published = publishingCanonicalReaderSegmentSidecar(
            payload,
            scheme: .ebook,
            store: store
        )
        let inlineFallback = try XCTUnwrap(published.headDescriptor)

        XCTAssertEqual(published.documentHTML, payload.documentHTML)
        XCTAssertEqual(published.canonicalSidecarByteCount, payload.segmentSidecar.count)
        XCTAssertNotNil(inlineFallback.range(of: Data("mnb-segment-metadata".utf8)))
        XCTAssertNotNil(inlineFallback.range(of: payload.segmentSidecar))
        XCTAssertNil(published.endpointURL)
        XCTAssertNil(published.signature)
        XCTAssertEqual(store.memoryUsageForTesting().byteCount, 0)
        XCTAssertEqual(store.diskUsageForTesting().byteCount, 0)
    }

    func testSpeechProgressSaturatesOverflowingUTF16Range() {
        XCTAssertEqual(
            ReaderTTSProgressEvaluator.fraction(
                text: "A😀B",
                spokenRange: NSRange(location: Int.max - 1, length: 10)
            ),
            1
        )
        XCTAssertEqual(
            ReaderTTSProgressEvaluator.fraction(
                text: "本文",
                spokenRange: NSRange(location: NSNotFound, length: 0)
            ),
            0
        )
        XCTAssertEqual(
            ReaderTTSProgressEvaluator.fraction(
                text: "本文",
                spokenRange: NSRange(location: -1, length: 1)
            ),
            0
        )
        XCTAssertEqual(
            ReaderTTSProgressEvaluator.fraction(
                text: "",
                spokenRange: NSRange(location: 0, length: 1)
            ),
            0
        )
    }

    func testUnversionedViewerAssetsDisableBrowserCaching() throws {
        let response = ebookHTTPResponse(
            url: try XCTUnwrap(URL(string: "ebook://ebook/load/viewer-assets/foliate-js/paginator.js")),
            mimeType: "text/javascript",
            byteCount: 123,
            textEncodingName: "utf-8",
            additionalHeaderFields: ebookViewerAssetCacheHeaderFields()
        )

        XCTAssertEqual(
            response.value(forHTTPHeaderField: "Cache-Control"),
            "no-store, no-cache, must-revalidate"
        )
        XCTAssertEqual(response.value(forHTTPHeaderField: "Pragma"), "no-cache")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Expires"), "0")
    }

    func testExternalizingCanonicalSidecarLeavesHTMLWithoutCanonicalSidecarUnchanged() {
        let html = "<html><head></head><body><p>本文</p></body></html>"

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .internalReader
        )

        XCTAssertEqual(result.documentHTML, Data(html.utf8))
        XCTAssertEqual(result.canonicalSidecarByteCount, 0)
        XCTAssertNil(result.endpointURL)
        XCTAssertNil(result.signature)
    }

    func testExternalizingCanonicalSidecarRetainsInlineMetadataWhenPublicationFails() {
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let html = """
        <html><head></head><body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c>
        <script id="mnb-segment-metadata" type="application/json" data-mnb-seg-meta="true">\(canonicalJSON)</script>
        </body></html>
        """
        let store = ReaderExternalSegmentSidecarStore(
            directoryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true),
            totalByteLimit: 1,
            countLimit: 1,
            diskByteLimit: 1,
            diskCountLimit: 1
        )

        let result = externalizingCanonicalReaderSegmentSidecar(
            in: Array(html.utf8),
            scheme: .internalReader,
            store: store
        )
        let output = String(decoding: result.documentHTML, as: UTF8.self)

        XCTAssertEqual(result.documentHTML, Data(html.utf8))
        XCTAssertTrue(output.contains("id=\"mnb-segment-metadata\""))
        XCTAssertNil(result.endpointURL)
        XCTAssertNil(result.signature)
    }

    func testProcessedSidecarCacheEnvelopeRoundTripsWithoutRescanningCombinedHTML() throws {
        let canonicalJSON = #"{"v":11,"t":{"語":[1]},"s":[]}"#
        let aggregateJSON = #"{"c":1,"j":["語"]}"#
        let html = """
        <html><head></head><body><p>本文</p>
        <script id="mnb-segment-metadata-aggregate" type="application/json">\(aggregateJSON)</script>
        <script id="mnb-segment-metadata" type="application/json" data-mnb-seg-meta="true">\(canonicalJSON)</script>
        </body></html>
        """

        let payload = try XCTUnwrap(splitCanonicalReaderSegmentSidecar(from: Array(html.utf8)))
        XCTAssertFalse(payload.isAuthoritativelyProcessed)
        let encoded = encodedEbookProcessedSectionCacheValue(payload)
        let decoded = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(encoded))
        let splitDocument = String(decoding: decoded.documentHTML, as: UTF8.self)

        XCTAssertFalse(splitDocument.contains("id=\"mnb-segment-metadata\""))
        XCTAssertTrue(splitDocument.contains("id=\"mnb-segment-metadata-aggregate\""))
        XCTAssertEqual(String(decoding: decoded.segmentSidecar, as: UTF8.self), canonicalJSON)

    }

    func testProcessedSidecarCacheEnvelopeRejectsTruncatedValue() throws {
        let html = "<html><body><script id=\"mnb-segment-metadata\">{}</script></body></html>"
        let payload = try XCTUnwrap(splitCanonicalReaderSegmentSidecar(from: Array(html.utf8)))
        let encoded = encodedEbookProcessedSectionCacheValue(payload)

        XCTAssertNil(decodedEbookProcessedSectionCacheValue(Array(encoded.dropLast())))
    }

    func testProcessedSidecarCacheEnvelopePreservesExplicitAuthority() throws {
        let successful = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data(
                "<html><body><m-c pid=\"p\"><m-s sid=\"s\" o=\"true\">記号だけ。</m-s></m-c></body></html>".utf8
            ),
            segmentSidecar: Data()
        )
        let fallback = EbookProcessedSectionPayload(
            documentHTML: Data("<html><body>未処理の本文</body></html>".utf8),
            segmentSidecar: Data()
        )

        let decodedSuccessful = try XCTUnwrap(
            decodedEbookProcessedSectionCacheValue(
                encodedEbookProcessedSectionCacheValue(successful)
            )
        )
        let decodedFallback = try XCTUnwrap(
            decodedEbookProcessedSectionCacheValue(
                encodedEbookProcessedSectionCacheValue(fallback)
            )
        )

        XCTAssertTrue(decodedSuccessful.isAuthoritativelyProcessed)
        XCTAssertFalse(decodedFallback.isAuthoritativelyProcessed)
    }

    func testProcessedSidecarCacheEnvelopeCannotPromoteUnmarkedSegmentFreeFallback() {
        let fallback = EbookProcessedSectionPayload(
            documentHTML: Data("<html><body>未処理の本文</body></html>".utf8),
            segmentSidecar: Data()
        )
        var encoded = encodedEbookProcessedSectionCacheValue(fallback)
        let authorityByteIndex = Array("MNBPSC5".utf8).count
            + (MemoryLayout<UInt64>.size * 2)
        encoded[authorityByteIndex] = 1

        XCTAssertNil(decodedEbookProcessedSectionCacheValue(encoded))
    }

    func testProcessedSidecarCacheEnvelopeRejectsPreStableIdentityVersion() throws {
        let html = "<html><body><script id=\"mnb-segment-metadata\">{}</script></body></html>"
        let payload = try XCTUnwrap(splitCanonicalReaderSegmentSidecar(from: Array(html.utf8)))
        var legacyEncoded = encodedEbookProcessedSectionCacheValue(payload)
        legacyEncoded.replaceSubrange(0..<7, with: Array("MNBPSC3".utf8))

        XCTAssertNil(decodedEbookProcessedSectionCacheValue(legacyEncoded))
    }

    func testProcessedSidecarCacheEnvelopeRejectsImplicitAuthorityVersion() throws {
        let payload = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data("<html><body>処理済み</body></html>".utf8),
            segmentSidecar: Data()
        )
        var legacyEncoded = encodedEbookProcessedSectionCacheValue(payload)
        legacyEncoded.replaceSubrange(0..<7, with: Array("MNBPSC4".utf8))

        XCTAssertNil(decodedEbookProcessedSectionCacheValue(legacyEncoded))
    }

    func testProcessedSidecarCacheRequiresDurableIdentityForEverySegment() {
        let documentHTML = Data("""
        <m-c pid="paragraph"><m-s sid="sentence" o="true">
        <m-m id="runtime"><m-t>text</m-t></m-m>
        </m-s></m-c>
        """.utf8)
        let sidecar = Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["text"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        let valid = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: documentHTML,
            segmentSidecar: sidecar
        )
        let missingSentenceIdentity = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: valid.documentHTML,
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["text"],"sid":[],"pid":["paragraph"]},"s":[["!runtime",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )
        let previousSchemaVersion = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: valid.documentHTML,
            segmentSidecar: Data(#"{"v":11,"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["text"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )
        let mismatchedDocumentIdentifier = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data(
                String(decoding: valid.documentHTML, as: UTF8.self)
                    .replacingOccurrences(of: "id=\"runtime\"", with: "id=\"other\"")
                    .utf8
            ),
            segmentSidecar: valid.segmentSidecar
        )
        let duplicateDocumentIdentifier = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data("""
            <m-c pid="paragraph"><m-s sid="sentence" o="true">
            <m-m id="runtime">A</m-m><m-m id="runtime">B</m-m>
            </m-s></m-c>
            """.utf8),
            segmentSidecar: sidecar
        )

        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(valid))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(missingSentenceIdentity))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(previousSchemaVersion))
        XCTAssertFalse(
            ebookProcessedSectionPayloadHasDurableSegmentIdentities(
                mismatchedDocumentIdentifier
            )
        )
        XCTAssertFalse(
            ebookProcessedSectionPayloadHasDurableSegmentIdentities(
                duplicateDocumentIdentifier
            )
        )
    }

    func testProcessedSidecarCacheRejectsMissingOrIncompleteSegmentCoverage() {
        let documentHTML = Data("""
        <m-c pid="paragraph"><m-s sid="sentence" o="true">
        <m-m id="a">A</m-m><m-m id="b">B</m-m>
        </m-s></m-c>
        """.utf8)
        let missingSidecar = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: documentHTML,
            segmentSidecar: Data()
        )
        let emptySidecar = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: documentHTML,
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":[],"x":[],"sid":[],"pid":[]},"s":[]}"#.utf8)
        )
        let incompleteSidecar = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: documentHTML,
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["A"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!a",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )
        let segmentFreeDocument = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data("<html><body><m-metadata>Plain text</m-metadata></body></html>".utf8),
            segmentSidecar: Data()
        )
        let implicitSegmentFreeDocument = EbookProcessedSectionPayload(
            documentHTML: Data("<html><body>日本語の未処理本文</body></html>".utf8),
            segmentSidecar: Data()
        )
        let nonAuthoritativeFallback = EbookProcessedSectionPayload(
            documentHTML: Data("<html><body>Raw fallback</body></html>".utf8),
            segmentSidecar: Data()
        )

        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(missingSidecar))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(emptySidecar))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(incompleteSidecar))
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(segmentFreeDocument))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(implicitSegmentFreeDocument))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(nonAuthoritativeFallback))
    }

    func testProcessedSidecarCacheBindsSentenceParagraphAndSurface() {
        let sidecar = Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["本文"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        let valid = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data("<m-c pid=\"paragraph\"><m-s sid=\"sentence\" o=\"true\"><m-m id=\"runtime\"><m-t>本文</m-t></m-m></m-s></m-c>".utf8),
            segmentSidecar: sidecar
        )
        func changed(_ original: String, _ replacement: String) -> EbookProcessedSectionPayload {
            EbookProcessedSectionPayload.successfulReaderProcessing(
                documentHTML: Data(
                    String(decoding: valid.documentHTML, as: UTF8.self)
                        .replacingOccurrences(of: original, with: replacement)
                        .utf8
                ),
                segmentSidecar: valid.segmentSidecar
            )
        }

        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(valid))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(changed("sid=\"sentence\"", "sid=\"other\"")))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(changed("pid=\"paragraph\"", "pid=\"other\"")))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(changed("<m-t>本文</m-t>", "<m-t>別文</m-t>")))
    }

    func testProcessedSidecarCacheRejectsNonIntegralAndBooleanTupleIndexes() {
        let document = Data("<m-c pid=\"paragraph\"><m-s sid=\"sentence\" o=\"true\"><m-m id=\"runtime\">本文</m-m></m-s></m-c>".utf8)
        let fractional = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: document,
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["本文"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",0.5,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )
        let boolean = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: document,
            segmentSidecar: Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["本文"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",true,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        )

        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(fractional))
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(boolean))
    }

    func testSuccessfulPayloadPreservesXHTMLBytesRubyEntitiesAndUnicodeWhitespace() {
        let nonbreakingSpace = "\u{00A0}"
        let body = """
        <body><m-c pid="paragraph"><m-s sid="sentence" o="true"><m-m id="runtime"><ruby><rb>学</rb><rt>がく</rt></ruby>&#xA0;校</m-m></m-s></m-c><img src="cover.jpg" /></body>
        """
        let source = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>A &amp; B</title></head>\(body)</html>
        """
        let sidecar = Data("""
        {"v":\(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["hash"],"x":["学\(nonbreakingSpace)校"],"sid":["sentence"],"pid":["paragraph"]},"s":[["!runtime",0,null,null,null,null,null,null,0,0,0]]}
        """.utf8)

        let payload = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data(source.utf8),
            segmentSidecar: sidecar
        )
        let output = String(decoding: payload.documentHTML, as: UTF8.self)

        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(output.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))
        XCTAssertTrue(output.contains("xmlns=\"http://www.w3.org/1999/xhtml\""))
        XCTAssertTrue(output.contains("<title>A &amp; B</title>"))
        XCTAssertTrue(output.contains(body))
        XCTAssertTrue(output.contains("<img src=\"cover.jpg\" />"))
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
    }

    func testAuthorityDigestIgnoresOnlyBodyInsertedMarkerAndBindsRubyText() throws {
        let html = """
        <body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m"><ruby><rb>猫</rb><rt>ねこ</rt></ruby></m-m></m-s></m-c></body>
        """
        let sidecar = Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["猫"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        let payload = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data(html.utf8),
            segmentSidecar: sidecar
        )

        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))

        var tamperedEnvelope = Data(encodedEbookProcessedSectionCacheValue(payload))
        let rubyRange = try XCTUnwrap(tamperedEnvelope.range(of: Data("ねこ".utf8)))
        tamperedEnvelope.replaceSubrange(rubyRange, with: Data("ネコ".utf8))

        XCTAssertNil(decodedEbookProcessedSectionCacheValue(Array(tamperedEnvelope)))
    }

    func testCompletionProofReadsVisibleNativeDataNodeMarkup() throws {
        let markup = "<m-s sid=\"s\" o=\"true\">猫　犬</m-s>"
        let source = try SwiftSoup.parse("<html><body><p></p></body></html>")
        let paragraph = try XCTUnwrap(source.select("p").first())
        try paragraph.appendChild(DataNode(Array(markup.utf8), []))
        let output = "<html><body><p>\(markup)</p></body></html>"
        let structured = try SwiftSoup.parse(output)

        XCTAssertEqual(readerVisibleSourceTextDigest(source), readerVisibleSourceTextDigest(structured))
        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: source))
        XCTAssertTrue(proof.complete(documentHTML: Data(output.utf8), segmentSidecar: Data()).isAuthoritativelyProcessed)

        let changedProof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: source))
        let changed = output.replacingOccurrences(of: "猫　犬", with: "猫　鳥")
        XCTAssertFalse(changedProof.complete(documentHTML: Data(changed.utf8), segmentSidecar: Data()).isAuthoritativelyProcessed)
    }

    func testRawMarkupProofPreservesAuthoredRubyAndExcludedContent() throws {
        let markup = "<m-s sid=\"s\" o=\"true\"><ruby>猫<rt>ねこ</rt></ruby></m-s><script>const 日本語 = true;</script>"
        let source = try SwiftSoup.parse("<html><body><p></p></body></html>")
        let paragraph = try XCTUnwrap(source.select("p").first())
        try paragraph.appendChild(DataNode(Array(markup.utf8), []))
        let output = "<html><body><p>\(markup)</p></body></html>"
        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: source))
        XCTAssertTrue(proof.complete(documentHTML: Data(output.utf8), segmentSidecar: Data()).isAuthoritativelyProcessed)

        let changedProof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: source))
        let changed = output.replacingOccurrences(of: "ねこ", with: "にゃん")
        XCTAssertFalse(changedProof.complete(documentHTML: Data(changed.utf8), segmentSidecar: Data()).isAuthoritativelyProcessed)
    }

    func testCompletionProofIsSourceBoundSingleUseAndCoversJapaneseScalarFamilies() {
        let source = "<html><body><m-s sid=\"s\" o=\"true\">本文</m-s></body></html>"
        let proof = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: source)
        let first = proof.complete(documentHTML: Data(source.utf8), segmentSidecar: Data())
        let second = proof.complete(documentHTML: Data(source.utf8), segmentSidecar: Data())

        XCTAssertTrue(first.isAuthoritativelyProcessed)
        XCTAssertFalse(second.isAuthoritativelyProcessed)

        for uncoveredJapanese in ["ｶﾀｶﾅ", "\u{1B001}", "々", "〳"] {
            let html = "<html><body>\(uncoveredJapanese)</body></html>"
            let result = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: html)
                .complete(documentHTML: Data(html.utf8), segmentSidecar: Data())
            XCTAssertFalse(result.isAuthoritativelyProcessed, uncoveredJapanese)
        }

        let changed = "<html><body><m-s sid=\"s\" o=\"true\">別文</m-s></body></html>"
        let sourceBound = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: source)
            .complete(documentHTML: Data(changed.utf8), segmentSidecar: Data())
        XCTAssertFalse(sourceBound.isAuthoritativelyProcessed)

        let rubySource = "<html><body><m-s sid=\"s\" o=\"true\"><ruby>猫<rt>ねこ</rt></ruby></m-s></body></html>"
        let changedRuby = "<html><body><m-s sid=\"s\" o=\"true\"><ruby class=\"mnb-src\">猫<rt>にゃん</rt></ruby></m-s></body></html>"
        let rubyBound = EbookReaderProcessingCompletionProof.forTesting(
            sourceHTML: rubySource
        ).complete(
            documentHTML: Data(changedRuby.utf8),
            segmentSidecar: Data()
        )
        XCTAssertFalse(rubyBound.isAuthoritativelyProcessed)

        let generatedRuby = "<html><body><m-s sid=\"s\" o=\"true\"><ruby class=\"mnb-gen\">本文<rt>ほんぶん</rt></ruby></m-s></body></html>"
        let generatedRubyResult = EbookReaderProcessingCompletionProof.forTesting(
            sourceHTML: source
        ).complete(
            documentHTML: Data(generatedRuby.utf8),
            segmentSidecar: Data()
        )
        XCTAssertTrue(generatedRubyResult.isAuthoritativelyProcessed)
    }

    func testZeroMatchCoverageExemptsNonRenderedContainersAndRubyAnnotations() {
        let html = """
        <body><script>const 日本語 = true;</script><style>.日本語 { color: red; }</style><ruby>A<rt>かな</rt><rp>（</rp></ruby> Plain text.</body>
        """
        let payload = EbookProcessedSectionPayload.successfulReaderProcessing(
            documentHTML: Data(html.utf8),
            segmentSidecar: Data()
        )

        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
    }

    func testIncompletePayloadCannotForgeOrPublishSidecarAuthority() {
        let document = Data("<m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">本文</m-m></m-s></m-c>".utf8)
        let sidecar = Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)
        let incomplete = EbookProcessedSectionPayload(
            documentHTML: document,
            segmentSidecar: sidecar
        )

        let published = publishingCanonicalReaderSegmentSidecar(
            incomplete,
            scheme: .ebook
        )

        XCTAssertFalse(incomplete.isAuthoritativelyProcessed)
        XCTAssertFalse(ebookProcessedSectionPayloadHasDurableSegmentIdentities(incomplete))
        XCTAssertNil(published.headDescriptor)
        XCTAssertNil(published.endpointURL)
        XCTAssertEqual(published.canonicalSidecarByteCount, 0)
    }

    func testHTMLTransformAppendingUncoveredJapaneseRevokesAuthority() async throws {
        let source = "<html><head></head><body><m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">本文</m-m></m-s></m-c></body></html>"
        let sidecar = Data(#"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["本文"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#.utf8)

        let result = try await ebookTextProcessor(
            contentURL: URL(string: "ebook://ebook/load/local/book.epub")!,
            sectionLocation: "chapter.xhtml",
            content: source,
            contentFingerprint: "content",
            isCacheWarmer: false,
            processReadabilityContent: nil,
            processHTMLDocument: { _, _, completionProof in
                completionProof.complete(
                    documentHTML: Data(source.utf8),
                    segmentSidecar: sidecar
                )
            },
            processHTMLBytes: nil,
            processHTML: { html, _ in
                html.replacingOccurrences(of: "</body>", with: "<p>未処理の追記</p></body>")
            }
        )
        let published = publishingCanonicalReaderSegmentSidecar(result, scheme: .ebook)

        XCTAssertFalse(result.isAuthoritativelyProcessed)
        XCTAssertNil(published.headDescriptor)
        XCTAssertNil(published.endpointURL)
    }

    func testInlineSharedReaderFontCSSInjectsBothDirectionalFamilies() throws {
        let doc = try SwiftSoup.parse("<html><head></head><body class=\"readability-mode\"><p>本文</p></body></html>")
        let css = """
        @font-face {
          font-family: 'YuKyokasho';
          src: url("data:font/woff2;base64,AAAA") format("woff2");
        }
        """

        try upsertInlineSharedReaderFontCSS(css, in: doc)

        let style = try XCTUnwrap(doc.getElementById("mnb-custom-fonts-inline"))
        let script = try XCTUnwrap(doc.getElementById("mnb-custom-fonts-inline-bootstrap"))
        let styleText = try style.html()
        let scriptText = try script.html()

        XCTAssertTrue(styleText.contains("font-family: 'YuKyokasho';"))
        XCTAssertTrue(styleText.contains("font-family: 'YuKyokasho Yoko';"))
        XCTAssertTrue(scriptText.contains("manabiReaderFontCSSText"))
        XCTAssertTrue(scriptText.contains("manabiReaderFontInjectionMode"))
        XCTAssertTrue(scriptText.contains("manabiHorizontalFontFamilyName"))
        XCTAssertTrue(scriptText.contains("manabiVerticalFontFamilyName"))
        XCTAssertEqual(try doc.getElementsByTag("html").first()?.attr("data-mnb-horizontal-font-family"), "YuKyokasho")
        XCTAssertEqual(try doc.getElementsByTag("html").first()?.attr("data-mnb-vertical-font-family"), "YuKyokasho Yoko")
        XCTAssertTrue((try doc.getElementsByTag("html").first()?.attr("style") ?? "").contains("--mnb-content-font: 'YuKyokasho';"))
        XCTAssertTrue((try doc.body()?.attr("style") ?? "").contains("--mnb-content-vertical-font: 'YuKyokasho Yoko';"))
    }

    func testResponseMetadataByteInjectionDecoratesUppercaseDocumentWithoutReserializingContent() {
        let html = "<!doctype html><HTML><HEAD><title>T</title></HEAD><BODY class=\"book\"><p>本文</p></BODY></HTML>"
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml?x=1&y=2",
            writingHint: EBookProcessedSectionWritingHint(
                direction: "vertical",
                writingMode: "vertical-rl"
            ),
            bodyAttributes: ["data-mnb-native-cache-outcome": "final-direct-hit"]
        ), as: UTF8.self)

        XCTAssertTrue(result.contains("<HEAD><base href=\"ebook://ebook/entry-source/token/chapter.xhtml?x=1&amp;y=2\">"))
        XCTAssertTrue(result.contains("<BODY class=\"book\""))
        XCTAssertTrue(result.contains("data-mnb-native-cache-outcome=\"final-direct-hit\""))
        XCTAssertTrue(result.contains("data-mnb-writing-direction=\"vertical\""))
        XCTAssertTrue(result.contains("data-mnb-writing-mode=\"vertical-rl\""))
        XCTAssertTrue(result.contains("<p>本文</p>"))
    }

    func testResponseMetadataByteInjectionWrapsHTMLFragment() {
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data("<section>本文</section>".utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: ["data-test": "ok"]
        ), as: UTF8.self)

        XCTAssertEqual(
            result,
            "<!doctype html><html><head><base href=\"ebook://ebook/entry-source/token/chapter.xhtml\"></head><body data-test=\"ok\"><section>本文</section></body></html>"
        )
    }

    func testResponseMetadataScannerHandlesGreaterThanInsideQuotedAttributesAndInjectsPresentation() {
        let html = "<HTML data-note='1>0'><HEAD data-note=\"2>1\"></HEAD><BODY data-note='3>2' style='color:red'>本文</BODY></HTML>"
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: ["data-response": "ready"],
            presentation: EbookSectionPresentation(
                revision: "presentation-1",
                bodyAttributes: ["data-mnb-dark-theme": "current"],
                bodyStyleProperties: [
                    "font-family": "'not allowlisted'",
                    "font-size": "18px",
                ]
            )
        ), as: UTF8.self)

        XCTAssertTrue(result.contains("<HEAD data-note=\"2>1\"><base href="))
        XCTAssertTrue(result.contains("<BODY data-note='3>2' style='color:red;font-size:18px!important;' data-mnb-dark-theme=\"current\" data-mnb-presentation-revision=\"presentation-1\" data-mnb-presentation-schema-version=\"1\" data-response=\"ready\">"))
    }

    func testResponseMetadataReplacesManagedPresentationAttributesBeforeLayout() {
        let html = """
        <html><head></head><body data-mnb-dark-theme="stale" data-mnb-settings-initialized="false" data-publisher="kept" style="color:red;font-size:9px">Text</body></html>
        """
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: EbookSectionPresentation(
                revision: "presentation-2",
                bodyAttributes: [
                    "data-mnb-dark-theme": "current",
                    "data-mnb-settings-initialized": "true",
                    "data-publisher": "not-allowlisted",
                ],
                bodyStyleProperties: [
                    "font-size": "18px",
                    "background": "red",
                    "font-weight": "600;display:none",
                ]
            )
        ), as: UTF8.self)

        XCTAssertEqual(result.components(separatedBy: "data-mnb-dark-theme=").count - 1, 1)
        XCTAssertEqual(result.components(separatedBy: "data-mnb-settings-initialized=").count - 1, 1)
        XCTAssertTrue(result.contains("data-mnb-dark-theme=\"current\""))
        XCTAssertTrue(result.contains("data-mnb-settings-initialized=\"true\""))
        XCTAssertTrue(result.contains("data-mnb-presentation-schema-version=\"1\""))
        XCTAssertTrue(result.contains("data-mnb-presentation-revision=\"presentation-2\""))
        XCTAssertTrue(result.contains("data-publisher=\"kept\""))
        XCTAssertFalse(result.contains("not-allowlisted"))
        XCTAssertTrue(result.contains("style=\"color:red;font-size:9px;font-size:18px!important;\""))
        XCTAssertFalse(result.contains("background:red"))
        XCTAssertFalse(result.contains("display:none"))
    }

    func testResponseMetadataScannerSkipsCommentsPIsCDATARawTextAndQuotedAttributes() {
        let html = """
        <?xml version="1.0" encoding="UTF-8"?>
        <?pi <html data-fake="1"><head></head><body> ?>
        <!-- <html data-comment="1"><head></head><body data-mnb-dark-theme="comment"> -->
        <![CDATA[<head></head><body>]]>
        <html data-note="<head><body>">
        <head data-attr="<body>">
            <title>Guide to <body> and <head></title>
            <meta name="summary" content="<body>fake</body>">
            <style>/* <body> */ body { color: black; }</style>
            <script src="empty.js"/>
            <script>const decoy = "<body><head>";</script>
        </head>
        <body class="real-chapter" data-mnb-dark-theme="stale"><p>本文</p></body>
        </html>
        """
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: ["data-response": "ready"],
            presentation: EbookSectionPresentation(
                revision: "presentation-3",
                bodyAttributes: ["data-mnb-dark-theme": "current"],
                bodyStyleProperties: ["font-size": "20px"]
            )
        ), as: UTF8.self)

        // Head payload must be injected inside the real <head>, not inside PIs/comments/CDATA/attributes.
        XCTAssertTrue(result.contains("<head data-attr=\"<body>\"><base href=\"ebook://ebook/entry-source/token/chapter.xhtml\">"), result)
        XCTAssertTrue(result.contains("<?pi <html data-fake=\"1\"><head></head><body> ?>"), result)
        XCTAssertTrue(result.contains("<!-- <html data-comment=\"1\"><head></head><body data-mnb-dark-theme=\"comment\"> -->"), result)
        XCTAssertTrue(result.contains("<![CDATA[<head></head><body>]]>"), result)
        XCTAssertTrue(result.contains("<title>Guide to <body> and <head></title>"), result)
        XCTAssertTrue(result.contains("<meta name=\"summary\" content=\"<body>fake</body>\">"), result)
        XCTAssertTrue(result.contains("<script>const decoy = \"<body><head>\";</script>"), result)

        // Body attributes and style must decorate the real <body> tag and strip stale managed attrs.
        XCTAssertTrue(
            result.contains("<body class=\"real-chapter\" style=\"font-size:20px!important;\" data-mnb-dark-theme=\"current\" data-mnb-presentation-revision=\"presentation-3\" data-mnb-presentation-schema-version=\"1\" data-response=\"ready\"><p>本文</p></body>"),
            result
        )
    }

    func testResponseMetadataMergesUnquotedBodyStyleWithoutDuplicateAttribute() {
        let presentation = EbookSectionPresentation(
            revision: "presentation-unquoted",
            bodyAttributes: ["data-mnb-dark-theme": "current"],
            bodyStyleProperties: [
                "--mnb-content-font": "'YuKyokasho Yoko'",
                "font-size": "18px",
            ]
        )

        let trailingStyleHTML = "<html><head></head><body style=color:red><p>本文</p></body></html>"
        let trailingResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(trailingStyleHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(trailingResult.components(separatedBy: "style=").count - 1, 1, trailingResult)
        XCTAssertTrue(
            trailingResult.contains("<body style=\"color:red;--mnb-content-font:&#39;YuKyokasho Yoko&#39;!important;font-size:18px!important;\" data-mnb-dark-theme=\"current\" data-mnb-presentation-revision=\"presentation-unquoted\" data-mnb-presentation-schema-version=\"1\"><p>本文</p></body>"),
            trailingResult
        )

        let middleStyleHTML = "<html><head></head><body style=color:red class=\"chapter\"><p>本文</p></body></html>"
        let middleResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(middleStyleHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(middleResult.components(separatedBy: "style=").count - 1, 1, middleResult)
        XCTAssertTrue(
            middleResult.contains("<body style=\"color:red;--mnb-content-font:&#39;YuKyokasho Yoko&#39;!important;font-size:18px!important;\" class=\"chapter\" data-mnb-dark-theme=\"current\" data-mnb-presentation-revision=\"presentation-unquoted\" data-mnb-presentation-schema-version=\"1\"><p>本文</p></body>"),
            middleResult
        )
    }

    func testResponseMetadataScannerIgnoresMidTokenQuotesClosingTagQuotesAndNonDoctypeQuotes() {
        let html = """
        <!bogus 'not a quote>
        <html><head><meta name=author content=O'Reilly></head '><body data-mnb-dark-theme="stale"><p>本文</p></body></html>
        """
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: EbookSectionPresentation(
                revision: "presentation-quotes",
                bodyAttributes: ["data-mnb-dark-theme": "current"],
                bodyStyleProperties: ["font-size": "18px"]
            )
        ), as: UTF8.self)

        XCTAssertTrue(
            result.contains("<head><base href=\"ebook://ebook/entry-source/token/chapter.xhtml\"><meta name=author content=O'Reilly></head '>"),
            result
        )
        XCTAssertEqual(result.components(separatedBy: "data-mnb-dark-theme=").count - 1, 1, result)
        XCTAssertTrue(
            result.contains("<body style=\"font-size:18px!important;\" data-mnb-dark-theme=\"current\" data-mnb-presentation-revision=\"presentation-quotes\" data-mnb-presentation-schema-version=\"1\"><p>本文</p></body>"),
            result
        )
    }

    func testResponseMetadataHandlesUnquotedStyleEdgeCasesAndFormFeedTagBoundary() throws {
        let presentation = EbookSectionPresentation(
            revision: "presentation-edge",
            bodyAttributes: ["data-mnb-dark-theme": "current"],
            bodyStyleProperties: ["font-size": "18px"]
        )
        let expectedAttrs = #"data-mnb-dark-theme="current" data-mnb-presentation-revision="presentation-edge" data-mnb-presentation-schema-version="1""#

        let quotedFontHTML = #"<html><head></head><body style=font-family:"YuMincho"><p>本文</p></body></html>"#
        let quotedFontResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(quotedFontHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(quotedFontResult.components(separatedBy: "style=").count - 1, 1, quotedFontResult)
        XCTAssertTrue(
            quotedFontResult.contains("<body style=\"font-family:&quot;YuMincho&quot;;font-size:18px!important;\" \(expectedAttrs)><p>本文</p></body>"),
            quotedFontResult
        )
        XCTAssertEqual(
            try SwiftSoup.parse(quotedFontResult).body()?.attr("style"),
            #"font-family:"YuMincho";font-size:18px!important;"#
        )

        let selfClosingHTML = "<html><head></head><body style=color:red/></html>"
        let selfClosingResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(selfClosingHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(selfClosingResult.components(separatedBy: "style=").count - 1, 1, selfClosingResult)
        XCTAssertTrue(
            selfClosingResult.contains("<body style=\"color:red;font-size:18px!important;\" \(expectedAttrs)/>"),
            selfClosingResult
        )
        XCTAssertEqual(
            try SwiftSoup.parse(selfClosingResult).body()?.attr("style"),
            "color:red;font-size:18px!important;"
        )

        let emptyStyleHTML = "<html><head></head><body style=><p>本文</p></body></html>"
        let emptyStyleResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(emptyStyleHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(emptyStyleResult.components(separatedBy: "style=").count - 1, 1, emptyStyleResult)
        XCTAssertFalse(emptyStyleResult.contains("style= style="), emptyStyleResult)
        XCTAssertTrue(
            emptyStyleResult.contains("<body style=\"font-size:18px!important;\" \(expectedAttrs)><p>本文</p></body>"),
            emptyStyleResult
        )
        XCTAssertEqual(
            try SwiftSoup.parse(emptyStyleResult).body()?.attr("style"),
            "font-size:18px!important;"
        )

        let spacedEmptyStyleHTML = "<html><head></head><body style= class=\"x\"><p>本文</p></body></html>"
        let spacedEmptyStyleResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(spacedEmptyStyleHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertEqual(spacedEmptyStyleResult.components(separatedBy: "style=").count - 1, 1, spacedEmptyStyleResult)
        XCTAssertFalse(spacedEmptyStyleResult.contains("style= style="), spacedEmptyStyleResult)
        XCTAssertEqual(
            try SwiftSoup.parse(spacedEmptyStyleResult).body()?.attr("style"),
            #"class="x";font-size:18px!important;"#
        )

        let formFeedHTML = "<html><head></head><body\u{0C}class=\"chapter\"><p>本文</p></body></html>"
        let formFeedResult = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(formFeedHTML.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            presentation: presentation
        ), as: UTF8.self)
        XCTAssertTrue(
            formFeedResult.contains("<body\u{0C}class=\"chapter\" style=\"font-size:18px!important;\" \(expectedAttrs)><p>本文</p></body>"),
            formFeedResult
        )
        let formFeedBody = try SwiftSoup.parse(formFeedResult).body()
        XCTAssertEqual(try formFeedBody?.attr("class"), "chapter")
        XCTAssertEqual(try formFeedBody?.attr("style"), "font-size:18px!important;")
        XCTAssertEqual(try formFeedBody?.attr("data-mnb-dark-theme"), "current")
    }

    func testResponseMetadataReplacesBodyAttributesAfterStraySlashInBodyTag() throws {
        let html = #"<html><head></head><body / data-mnb-writing-mode="horizontal-tb" style="color:red"><p>本文</p></body></html>"#
        let result = String(decoding: ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8),
            baseURL: "ebook://ebook/entry-source/token/chapter.xhtml",
            writingHint: EBookProcessedSectionWritingHint(
                direction: "vertical",
                writingMode: "vertical-rl"
            ),
            bodyAttributes: [:],
            presentation: EbookSectionPresentation(
                revision: "presentation-stray-slash",
                bodyAttributes: ["data-mnb-dark-theme": "current"],
                bodyStyleProperties: ["font-size": "18px"]
            )
        ), as: UTF8.self)

        XCTAssertEqual(result.components(separatedBy: "data-mnb-writing-mode=").count - 1, 1, result)
        XCTAssertFalse(result.contains("data-mnb-writing-mode=\"horizontal-tb\""), result)
        XCTAssertTrue(result.contains("data-mnb-writing-mode=\"vertical-rl\""), result)
        XCTAssertEqual(result.components(separatedBy: "style=").count - 1, 1, result)
        XCTAssertTrue(result.contains("style=\"color:red;font-size:18px!important;\""), result)
        let body = try SwiftSoup.parse(result).body()
        XCTAssertEqual(try body?.attr("data-mnb-writing-mode"), "vertical-rl")
        XCTAssertEqual(try body?.attr("style"), "color:red;font-size:18px!important;")
        XCTAssertEqual(try body?.attr("data-mnb-dark-theme"), "current")
    }

    func testNativeSectionPrewarmReadsEntryAndRunsCacheWarmerProcessor() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageRoot = temporaryRoot
            .appendingPathComponent("book.epub", isDirectory: true)
        let contentDirectory = packageRoot
            .appendingPathComponent("item/xhtml", isDirectory: true)
        let chapterURL = contentDirectory
            .appendingPathComponent("chapter.xhtml")
        let chapterHTML = "<html><body>native prewarm</body></html>"

        try FileManager.default.createDirectory(at: contentDirectory, withIntermediateDirectories: true)
        try Data(chapterHTML.utf8).write(to: chapterURL)
        defer {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }

        let source = try ReaderPackageEntrySource(localURL: packageRoot)
        let contentURL = URL(string: "ebook://ebook/load/local/Books/test.epub")!
        let actor = EBookProcessingActor(
            ebookTextProcessor: { receivedContentURL, sectionHref, text, _, isCacheWarmer, _, _, _, _ in
                XCTAssertEqual(receivedContentURL, contentURL)
                XCTAssertEqual(sectionHref, "item/xhtml/chapter.xhtml")
                XCTAssertEqual(text, chapterHTML)
                XCTAssertTrue(isCacheWarmer)
                return ebookTestPayload("<html><body>processed</body></html>")
            },
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        let result = try await actor.prewarm(
            contentURL: contentURL,
            sectionHref: "item/xhtml/chapter.xhtml",
            source: source
        )

        XCTAssertEqual(result.sectionHref, "item/xhtml/chapter.xhtml")
        XCTAssertEqual(result.requestBytes, chapterHTML.utf8.count)
        XCTAssertEqual(result.responseBytes, "<html><body>processed</body></html>".utf8.count)
        XCTAssertTrue(result.pageStatsRequested)
        XCTAssertEqual(result.pageStatsOutcome, .unsupported)
    }

    func testNativeSectionPrewarmDecodesUTF16PackageTextBeforeProcessing() async throws {
        let chapterHTML = "<?xml version=\"1.0\"?><html><body>日本語の章</body></html>"
        let littleEndian = try XCTUnwrap(chapterHTML.data(using: .utf16LittleEndian))
        let bigEndian = try XCTUnwrap(chapterHTML.data(using: .utf16BigEndian))
        let encodings: [(String, Data)] = [
            ("utf8", Data(chapterHTML.utf8)),
            ("utf16le-bom", Data([0xFF, 0xFE]) + littleEndian),
            ("utf16be-bom", Data([0xFE, 0xFF]) + bigEndian),
            ("utf16le", littleEndian),
            ("utf16be", bigEndian),
        ]
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let contentURL = URL(string: "ebook://ebook/load/local/Books/encoding.epub")!

        for (name, entryData) in encodings {
            let sectionHref = name + ".xhtml"
            try entryData.write(to: temporaryRoot.appendingPathComponent(sectionHref))
            let source = try ReaderPackageEntrySource(localURL: temporaryRoot)
            let processed = expectation(description: "processor receives decoded \(name) text")
            let actor = EBookProcessingActor(
                ebookTextProcessor: { receivedURL, receivedHref, text, fingerprint, isCacheWarmer, _, _, _, _ in
                    XCTAssertEqual(receivedURL, contentURL)
                    XCTAssertEqual(receivedHref, sectionHref)
                    XCTAssertEqual(text, chapterHTML, name)
                    XCTAssertEqual(fingerprint, ebookProcessDataFingerprint(entryData))
                    XCTAssertTrue(isCacheWarmer)
                    processed.fulfill()
                    return ebookTestPayload("<html><body>processed</body></html>")
                },
                processReadabilityContent: nil,
                processHTMLDocument: nil,
                processHTMLBytes: nil,
                processHTML: nil
            )
            let result = try await actor.prewarm(
                contentURL: contentURL, sectionHref: sectionHref, source: source
            )
            await fulfillment(of: [processed], timeout: 1)
            XCTAssertEqual(result.sectionHref, sectionHref)
            XCTAssertEqual(result.requestBytes, entryData.count)
        }
    }

    func testReaderPackageDirectorySourceRejectsSymlinksEscapingThePackageRoot() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageRoot = temporaryRoot
            .appendingPathComponent("book.epub", isDirectory: true)
        let internalFileURL = packageRoot.appendingPathComponent("internal.xhtml")
        let outsideFileURL = temporaryRoot.appendingPathComponent("outside.xhtml")
        let internalLinkURL = packageRoot.appendingPathComponent("internal-link.xhtml")
        let escapingLinkURL = packageRoot.appendingPathComponent("escaping-link.xhtml")

        try FileManager.default.createDirectory(at: packageRoot, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: internalFileURL)
        try Data("outside".utf8).write(to: outsideFileURL)
        try FileManager.default.createSymbolicLink(at: internalLinkURL, withDestinationURL: internalFileURL)
        try FileManager.default.createSymbolicLink(at: escapingLinkURL, withDestinationURL: outsideFileURL)
        defer {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }

        let source = try ReaderPackageEntrySource(localURL: packageRoot)
        XCTAssertEqual(
            String(decoding: try source.readEntry(subpath: "internal-link.xhtml"), as: UTF8.self),
            "inside"
        )
        let enumeratedPaths = try source.enumerateEntries().map(\.path)
        XCTAssertTrue(enumeratedPaths.contains("internal-link.xhtml"))
        XCTAssertFalse(enumeratedPaths.contains("escaping-link.xhtml"))
        XCTAssertThrowsError(try source.readEntry(subpath: "escaping-link.xhtml")) { error in
            guard case ReaderPackageEntrySourceError.invalidSubpath = error else {
                XCTFail("Expected invalidSubpath, received \(error)")
                return
            }
        }
    }

    func testReaderPackageDirectoryEnumerationHandlesStandardizedRootPaths() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageRoot = temporaryRoot
            .appendingPathComponent("book.epub", isDirectory: true)
        let contentDirectory = packageRoot
            .appendingPathComponent("OPS", isDirectory: true)
        let chapterURL = contentDirectory
            .appendingPathComponent("chapter1.xhtml")

        try FileManager.default.createDirectory(at: contentDirectory, withIntermediateDirectories: true)
        try Data("<html></html>".utf8).write(to: chapterURL)
        defer {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }

        let source = try ReaderPackageEntrySource(localURL: packageRoot)
        let entries = try source.enumerateEntries()

        XCTAssertEqual(entries.map(\.path), ["OPS/chapter1.xhtml"])
    }

    func testReaderPackageEntrySourceCacheEvictsLeastRecentlyUsedBooks() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        func makePackage(index: Int) throws -> (packageURL: URL, readerURL: URL) {
            let packageURL = temporaryRoot
                .appendingPathComponent("book-\(index).epub", isDirectory: true)
            try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
            try Data("<html>\(index)</html>".utf8)
                .write(to: packageURL.appendingPathComponent("chapter.xhtml"))
            var components = URLComponents(string: "ebook://ebook/load/local/Books/book-\(index).epub")!
            components.queryItems = [
                URLQueryItem(name: "diagnosticLocalFilePath", value: packageURL.path),
            ]
            return (packageURL, try XCTUnwrap(components.url))
        }

        let first = try makePackage(index: 1)
        let second = try makePackage(index: 2)
        let third = try makePackage(index: 3)
        let fourth = try makePackage(index: 4)
        let cache = ReaderPackageEntrySourceCache(countLimit: 2)
        let fileManager = ReaderFileManager()

        _ = try await cache.cachedSource(forPackageURL: first.readerURL, readerFileManager: fileManager)
        _ = try await cache.cachedSource(forPackageURL: second.readerURL, readerFileManager: fileManager)
        _ = try await cache.cachedSource(forPackageURL: third.readerURL, readerFileManager: fileManager)

        let initialCount = await cache.cachedSourceCountForTesting()
        let initialOrder = await cache.cachedSourcePathsInLRUOrderForTesting()
        XCTAssertEqual(initialCount, 2)
        XCTAssertEqual(
            initialOrder,
            [second.packageURL.standardizedFileURL.path, third.packageURL.standardizedFileURL.path]
        )

        _ = try await cache.cachedSource(forPackageURL: second.readerURL, readerFileManager: fileManager)
        _ = try await cache.cachedSource(forPackageURL: fourth.readerURL, readerFileManager: fileManager)

        let finalOrder = await cache.cachedSourcePathsInLRUOrderForTesting()
        XCTAssertEqual(
            finalOrder,
            [second.packageURL.standardizedFileURL.path, fourth.packageURL.standardizedFileURL.path]
        )
    }

    func testReaderPackageEntrySourceCacheDoesNotPublishFromAnAlreadyCancelledRequest() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageURL = temporaryRoot.appendingPathComponent("cancelled.epub", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try Data("<html></html>".utf8)
            .write(to: packageURL.appendingPathComponent("chapter.xhtml"))
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        var continuation: AsyncStream<Void>.Continuation!
        let startStream = AsyncStream<Void> { continuation = $0 }
        var components = URLComponents(string: "ebook://ebook/load/local/Books/cancelled.epub")!
        components.queryItems = [
            URLQueryItem(name: "diagnosticLocalFilePath", value: packageURL.path),
        ]
        let readerURL = try XCTUnwrap(components.url)
        let cache = ReaderPackageEntrySourceCache(countLimit: 2)
        let fileManager = ReaderFileManager()

        let request = Task {
            var iterator = startStream.makeAsyncIterator()
            _ = await iterator.next()
            return try await cache.cachedSource(
                forPackageURL: readerURL,
                readerFileManager: fileManager
            )
        }
        await Task.yield()
        request.cancel()
        continuation.yield(())
        continuation.finish()

        do {
            _ = try await request.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
        let cachedCount = await cache.cachedSourceCountForTesting()
        XCTAssertEqual(cachedCount, 0)
    }

    func testReaderPackageArchiveSourceEnumeratesAndReadsEntriesWithoutExpansion() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let archiveURL = temporaryRoot.appendingPathComponent("book.epub")
        let chapterPath = "OPS/chapter1.xhtml"
        let chapterHTML = "<html><body>chapter</body></html>"

        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }
        guard let archive = Archive(url: archiveURL, accessMode: .create) else {
            XCTFail("Expected archive to be created")
            return
        }
        try archive.addEntry(with: chapterPath, type: .file, uncompressedSize: Int64(chapterHTML.utf8.count)) { position, size in
            let bytes = Array(chapterHTML.utf8)
            return Data(bytes[Int(position)..<Int(position) + size])
        }

        let source = try ReaderPackageEntrySource(localURL: archiveURL)
        let entries = try source.enumerateEntries()

        XCTAssertEqual(entries.map(\.path), [chapterPath])
        XCTAssertEqual(String(decoding: try source.readEntry(subpath: chapterPath), as: UTF8.self), chapterHTML)
    }

    func testPackageSourcesPreserveDecodedFilenameWhitespace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent("unpacked", isDirectory: true)
        let archiveURL = root.appendingPathComponent("book.epub")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = [
            "chapter.xhtml", " chapter.xhtml", "chapter.xhtml ", " chapter.xhtml ",
            "OPS/chapter.xhtml", "OPS/chapter.xhtml ", " ", "chapter%20.xhtml",
        ]
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("OPS", isDirectory: true),
            withIntermediateDirectories: true)
        let archive = try XCTUnwrap(Archive(url: archiveURL, accessMode: .create))
        for (index, path) in paths.enumerated() {
            let data = Data("chapter-\(index)".utf8)
            try data.write(to: directory.appendingPathComponent(path))
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) {
                position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }

        for packageURL in [directory, archiveURL] {
            let source = try ReaderPackageEntrySource(localURL: packageURL)
            let entries = try source.enumerateEntries()
            XCTAssertEqual(Set(entries.map(\.path)), Set(paths), packageURL.path)
            for (index, path) in paths.enumerated() {
                XCTAssertEqual(try ReaderPackageEntrySource.sanitizeSubpath(path), path)
                XCTAssertEqual(try source.readEntry(subpath: path),
                    Data("chapter-\(index)".utf8), path)
            }
        }
    }

    func testDecodedPackagePathValidationStillRejectsUnsafeComponents() {
        for path in [
            "", "/", "/chapter.xhtml", "../chapter.xhtml", "./chapter.xhtml",
            "OPS/../chapter.xhtml", "OPS/./chapter.xhtml", "OPS//chapter.xhtml",
            "OPS/chapter.xhtml/", "OPS\\chapter.xhtml",
        ] {
            XCTAssertThrowsError(try ReaderPackageEntrySource.sanitizeSubpath(path), path) { error in
                guard case ReaderPackageEntrySourceError.invalidSubpath = error else {
                    return XCTFail("Expected invalidSubpath for \(path), got \(error)")
                }
            }
        }
    }

    func testReaderPackageArchiveSourceAdvertisesOnlyFirstAddressableEntryPerPath() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let archiveURL = temporaryRoot.appendingPathComponent("book.epub")
        let firstEntryData = Data("first".utf8)
        let duplicateEntryData = Data("second-is-longer".utf8)

        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        guard let archive = Archive(url: archiveURL, accessMode: .create) else {
            XCTFail("Expected archive to be created")
            return
        }
        func addEntry(path: String, data: Data) throws {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count)
            ) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }

        try addEntry(path: "OPS/chapter.xhtml", data: firstEntryData)
        try addEntry(path: "../outside.xhtml", data: Data("outside".utf8))
        try addEntry(path: "OPS\\windows.xhtml", data: Data("windows".utf8))
        try addEntry(path: "OPS/chapter.xhtml", data: duplicateEntryData)

        let source = try ReaderPackageEntrySource(localURL: archiveURL)

        XCTAssertEqual(
            try source.enumerateEntries(),
            [ReaderPackageEntryMetadata(path: "OPS/chapter.xhtml", size: firstEntryData.count)]
        )
        XCTAssertEqual(
            String(decoding: try source.readEntry(subpath: "OPS/chapter.xhtml"), as: UTF8.self),
            "first"
        )
        XCTAssertThrowsError(try source.readEntry(subpath: "../outside.xhtml"))
        XCTAssertThrowsError(try source.readEntry(subpath: "OPS\\windows.xhtml"))
    }

    func testReaderPackageResourceLimitsRejectArchiveEntryCountAndAggregateSize() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let archiveURL = temporaryRoot.appendingPathComponent("limited.epub")
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        guard let archive = Archive(url: archiveURL, accessMode: .create) else {
            XCTFail("Expected archive to be created")
            return
        }
        let first = Data(repeating: 1, count: 4)
        let second = Data(repeating: 2, count: 4)
        for (path, data) in [("one.xhtml", first), ("two.xhtml", second)] {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }

        let countLimited = try ReaderPackageEntrySource(
            localURL: archiveURL,
            limits: ReaderPackageResourceLimits(
                maxEntryCount: 1,
                maxEntryBytes: 10,
                maxAggregateUncompressedBytes: 100
            )
        )
        XCTAssertThrowsError(try countLimited.enumerateEntries()) { error in
            guard case ReaderPackageEntrySourceError.entryCountExceeded(limit: 1) = error else {
                XCTFail("Expected entry-count limit, received \(error)")
                return
            }
        }

        let aggregateLimited = try ReaderPackageEntrySource(
            localURL: archiveURL,
            limits: ReaderPackageResourceLimits(
                maxEntryCount: 10,
                maxEntryBytes: 10,
                maxAggregateUncompressedBytes: 7
            )
        )
        XCTAssertThrowsError(try aggregateLimited.enumerateEntries()) { error in
            guard case ReaderPackageEntrySourceError.aggregateSizeExceeded(_, 7) = error else {
                XCTFail("Expected aggregate-size limit, received \(error)")
                return
            }
        }
    }

    func testReaderPackageDirectoryReadStreamsAndRejectsAdvertisedEntrySize() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let packageRoot = temporaryRoot.appendingPathComponent("limited.epub", isDirectory: true)
        try FileManager.default.createDirectory(at: packageRoot, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 8).write(to: packageRoot.appendingPathComponent("chapter.xhtml"))
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let source = try ReaderPackageEntrySource(
            localURL: packageRoot,
            limits: ReaderPackageResourceLimits(
                maxEntryCount: 10,
                maxEntryBytes: 4,
                maxAggregateUncompressedBytes: 100
            )
        )
        XCTAssertThrowsError(try source.readEntry(subpath: "chapter.xhtml")) { error in
            guard case ReaderPackageEntrySourceError.entrySizeExceeded(
                path: "chapter.xhtml",
                size: 8,
                limit: 4
            ) = error else {
                XCTFail("Expected per-entry limit, received \(error)")
                return
            }
        }
    }

    func testReaderPackageSourceReportsCorruptArchiveAsTypedError() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let archiveURL = temporaryRoot.appendingPathComponent("corrupt.epub")
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        try Data("not a ZIP archive".utf8).write(to: archiveURL)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        XCTAssertThrowsError(try ReaderPackageEntrySource(localURL: archiveURL)) { error in
            guard case ReaderPackageEntrySourceError.packageCorrupt = error else {
                XCTFail("Expected typed corrupt-package error, received \(error)")
                return
            }
        }
    }

    func testCacheWarmerProcessingReturnsProcessedContent() async throws {
        let expectedHTML = "<html><body><manabi-segment>cached</manabi-segment></body></html>"
        let actor = EBookProcessingActor(
            ebookTextProcessor: { _, _, _, _, _, _, _, _, _ in ebookTestPayload(expectedHTML) },
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        let result = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/title.xhtml",
            text: "<html><body>raw</body></html>",
            isCacheWarmer: true
        )

        XCTAssertEqual(String(decoding: result.documentHTML, as: UTF8.self), expectedHTML)
    }

    func testCacheWarmerWithoutProcessorFallsBackToOriginalText() async throws {
        let originalText = "<html><body>raw</body></html>"
        let actor = EBookProcessingActor(
            ebookTextProcessor: nil,
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        let result = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/title.xhtml",
            text: originalText,
            isCacheWarmer: true
        )

        XCTAssertEqual(String(decoding: result.documentHTML, as: UTF8.self), originalText)
        XCTAssertFalse(result.isAuthoritativelyProcessed)
    }

    func testEbookTextProcessorPropagatesCancellation() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/test.epub"))

        do {
            _ = try await ebookTextProcessor(
                contentURL: contentURL,
                sectionLocation: "item/xhtml/title.xhtml",
                content: "<html><body>Original</body></html>",
                contentFingerprint: "fingerprint",
                isCacheWarmer: false,
                processReadabilityContent: { _, _, _, _, _, _, _ in
                    throw CancellationError()
                },
                processHTMLDocument: nil,
                processHTMLBytes: nil,
                processHTML: nil
            )
            XCTFail("Cancellation must not become a successful raw section response")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testEbookTextProcessorRejectsSuccessfulReadabilityResultAfterTaskCancellation() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/test.epub"))
        let task = Task {
            try await ebookTextProcessor(
                contentURL: contentURL,
                sectionLocation: "item/xhtml/title.xhtml",
                content: "<html><body>Original</body></html>",
                contentFingerprint: "fingerprint",
                isCacheWarmer: false,
                processReadabilityContent: { content, _, sectionURL, _, _, _, _ in
                    withUnsafeCurrentTask { currentTask in
                        currentTask?.cancel()
                    }
                    return try SwiftSoup.parse(content, sectionURL?.absoluteString ?? "")
                },
                processHTMLDocument: nil,
                processHTMLBytes: nil,
                processHTML: nil
            )
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled processing must not publish a successful document")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testEbookTextProcessorTreatsTaskCancellationAsCancellationEvenForAnotherError() async throws {
        enum ExpectedProcessingError: Error {
            case failedAfterCancellation
        }

        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/test.epub"))
        let task = Task {
            try await ebookTextProcessor(
                contentURL: contentURL,
                sectionLocation: "item/xhtml/title.xhtml",
                content: "<html><body>Original</body></html>",
                contentFingerprint: "fingerprint",
                isCacheWarmer: false,
                processReadabilityContent: { _, _, _, _, _, _, _ in
                    withUnsafeCurrentTask { currentTask in
                        currentTask?.cancel()
                    }
                    throw ExpectedProcessingError.failedAfterCancellation
                },
                processHTMLDocument: nil,
                processHTMLBytes: nil,
                processHTML: nil
            )
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled processing must not become a recoverable raw fallback")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testEbookTextProcessorMarksRecoverableFallbackAsNonAuthoritative() async throws {
        enum ExpectedProcessingError: Error {
            case failed
        }

        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/Books/test.epub"))
        let originalText = "<html><body>Original</body></html>"
        let result = try await ebookTextProcessor(
            contentURL: contentURL,
            sectionLocation: "item/xhtml/title.xhtml",
            content: originalText,
            contentFingerprint: "fingerprint",
            isCacheWarmer: false,
            processReadabilityContent: { _, _, _, _, _, _, _ in
                throw ExpectedProcessingError.failed
            },
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        XCTAssertEqual(String(decoding: result.documentHTML, as: UTF8.self), originalText)
        XCTAssertTrue(result.segmentSidecar.isEmpty)
        XCTAssertFalse(result.isAuthoritativelyProcessed)
    }

    func testPartiallyMutatedReaderFailureIsNonAuthoritativeAndIsNotCached() async throws {
        enum ExpectedProcessingError: Error {
            case failedAfterPartialMutation
        }

        let cacheWriteCount = EbookTestInvocationCounter()
        let source = "<html><body>Original</body></html>"
        let actor = EBookProcessingActor(
            ebookProcessedTextCacheWriter: { _, _, _, _ in
                await cacheWriteCount.increment()
            },
            ebookTextProcessor: ebookTextProcessor,
            processReadabilityContent: nil,
            processHTMLDocument: { document, _, _ in
                try document.body()?.append("<m-m id='partial'>猫</m-m>")
                throw ExpectedProcessingError.failedAfterPartialMutation
            },
            processHTMLBytes: nil,
            processHTML: nil
        )

        let result = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/partial.xhtml",
            text: source,
            contentFingerprint: "partial-fingerprint",
            isCacheWarmer: false
        )

        XCTAssertEqual(result.documentHTML, Data(source.utf8))
        XCTAssertTrue(result.segmentSidecar.isEmpty)
        XCTAssertFalse(result.isAuthoritativelyProcessed)
        let writeCount = await cacheWriteCount.count
        XCTAssertEqual(writeCount, 0)
    }

    func testSectionProcessingDeduperCoalescesEquivalentInFlightRequests() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let gate = EbookTestGate()
        let invocationCounter = EbookTestInvocationCounter()
        let started = expectation(description: "processing starts")
        let deduper = EBookSectionProcessingDeduper()

        let firstTask = Task {
            try await deduper.process(key: key) {
                await invocationCounter.increment()
                started.fulfill()
                await gate.waitUntilReleased()
                return ebookTestPayload("shared")
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let secondTask = Task {
            try await deduper.process(key: key) {
                XCTFail("Equivalent in-flight work should reuse the active operation")
                return ebookTestPayload("duplicate")
            }
        }
        for _ in 0..<1_000 {
            if await deduper.inFlightWaiterCountForTesting(key: key) > 0 {
                break
            }
            await Task.yield()
        }
        let waiterCount = await deduper.inFlightWaiterCountForTesting(key: key)
        XCTAssertEqual(waiterCount, 1)
        await gate.release()

        let first = try await firstTask.value
        let second = try await secondTask.value
        let invocationCount = await invocationCounter.count
        XCTAssertEqual(String(decoding: first.payload.documentHTML, as: UTF8.self), "shared")
        XCTAssertEqual(String(decoding: second.payload.documentHTML, as: UTF8.self), "shared")
        XCTAssertFalse(first.didCoalesce)
        XCTAssertTrue(second.didCoalesce)
        XCTAssertEqual(invocationCount, 1)
    }

    func testSectionProcessingDeduperKeepsSharedProducerAliveWhenOriginalCallerIsCancelled() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let gate = EbookTestGate()
        let invocationCounter = EbookTestInvocationCounter()
        let started = expectation(description: "shared producer starts")
        let deduper = EBookSectionProcessingDeduper()

        let originalCaller = Task {
            try await deduper.process(key: key) {
                await invocationCounter.increment()
                started.fulfill()
                await gate.waitUntilReleased()
                try Task.checkCancellation()
                return ebookTestPayload("shared-after-cancellation")
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let activeWaiter = Task {
            try await deduper.process(key: key) {
                XCTFail("The active waiter must reuse the independent shared producer")
                return ebookTestPayload("duplicate")
            }
        }
        for _ in 0..<1_000 {
            if await deduper.inFlightWaiterCountForTesting(key: key) > 0 {
                break
            }
            await Task.yield()
        }
        let waiterCount = await deduper.inFlightWaiterCountForTesting(key: key)
        XCTAssertEqual(waiterCount, 1)

        originalCaller.cancel()
        await gate.release()

        do {
            _ = try await originalCaller.value
            XCTFail("The cancelled caller must retain its own cancellation result")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }

        let activeResult = try await activeWaiter.value
        XCTAssertEqual(
            String(decoding: activeResult.payload.documentHTML, as: UTF8.self),
            "shared-after-cancellation"
        )
        XCTAssertTrue(activeResult.didCoalesce)
        let invocationCount = await invocationCounter.count
        XCTAssertEqual(invocationCount, 1)
    }

    func testSectionProcessingDeduperCancelledWaiterReturnsBeforeSharedProducerCompletes() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let gate = EbookTestGate()
        let started = expectation(description: "shared producer starts")
        let cancelledWaiterFinished = expectation(description: "cancelled waiter finishes promptly")
        let deduper = EBookSectionProcessingDeduper()

        let activeCaller = Task {
            try await deduper.process(key: key) {
                started.fulfill()
                await gate.waitUntilReleased()
                return ebookTestPayload("active-result")
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let cancelledWaiter = Task {
            try await deduper.process(key: key) {
                XCTFail("The coalesced waiter must not start another producer")
                return ebookTestPayload("duplicate")
            }
        }
        for _ in 0..<1_000 {
            if await deduper.inFlightWaiterCountForTesting(key: key) > 0 {
                break
            }
            await Task.yield()
        }

        let cancellationObserver = Task {
            do {
                _ = try await cancelledWaiter.value
                XCTFail("The cancelled waiter must not wait for the shared producer")
            } catch is CancellationError {
                cancelledWaiterFinished.fulfill()
            } catch {
                XCTFail("Expected CancellationError, received \(error)")
            }
        }
        cancelledWaiter.cancel()
        await fulfillment(of: [cancelledWaiterFinished], timeout: 1)

        await gate.release()
        let activeResult = try await activeCaller.value
        _ = await cancellationObserver.result
        XCTAssertEqual(String(decoding: activeResult.payload.documentHTML, as: UTF8.self), "active-result")
    }

    func testSectionProcessingDeduperCancelsProducerWhenItsLastWaiterCancels() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let producerStarted = expectation(description: "producer starts")
        let producerCancelled = expectation(description: "orphaned producer is cancelled")
        let callerCancelled = expectation(description: "last waiter finishes with cancellation")
        let deduper = EBookSectionProcessingDeduper()

        let onlyCaller = Task {
            try await deduper.process(key: key) {
                producerStarted.fulfill()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    return ebookTestPayload("unexpected")
                } onCancel: {
                    producerCancelled.fulfill()
                }
            }
        }
        await fulfillment(of: [producerStarted], timeout: 1)

        let cancellationObserver = Task {
            do {
                _ = try await onlyCaller.value
                XCTFail("The last cancelled waiter must not receive a result")
            } catch is CancellationError {
                callerCancelled.fulfill()
            } catch {
                XCTFail("Expected CancellationError, received \(error)")
            }
        }
        onlyCaller.cancel()
        await fulfillment(of: [callerCancelled, producerCancelled], timeout: 1)
        _ = await cancellationObserver.result

        let replacement = try await deduper.process(key: key) {
            ebookTestPayload("replacement")
        }
        XCTAssertEqual(String(decoding: replacement.payload.documentHTML, as: UTF8.self), "replacement")
        XCTAssertFalse(replacement.didCoalesce)
    }

    func testProcessedSectionCacheProbePreservesCancellationAfterReaderReturns() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let gate = EbookTestGate()
        let cacheReadStarted = expectation(description: "cache read starts")

        let probe = Task {
            try await probeEbookProcessedSectionCache(
                reader: { _, _, _ in
                    cacheReadStarted.fulfill()
                    await gate.waitUntilReleased()
                    return nil
                },
                contentURL: contentURL,
                location: "chapter.xhtml",
                contentFingerprint: "fingerprint"
            )
        }
        await fulfillment(of: [cacheReadStarted], timeout: 1)
        probe.cancel()
        await gate.release()

        do {
            _ = try await probe.value
            XCTFail("Cancellation must not become a cache miss")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testProcessedSectionCacheProbePropagatesReaderCancellation() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))

        do {
            _ = try await probeEbookProcessedSectionCache(
                reader: { _, _, _ in throw CancellationError() },
                contentURL: contentURL,
                location: "chapter.xhtml",
                contentFingerprint: "fingerprint"
            )
            XCTFail("Reader cancellation must not become a cache miss")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testProcessedSectionCacheProbeRejectsCancellationWithoutAReader() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let gate = EbookTestGate()
        let probeStarted = expectation(description: "probe starts")
        let probe = Task {
            probeStarted.fulfill()
            await gate.waitUntilReleased()
            try await probeEbookProcessedSectionCache(
                reader: nil,
                contentURL: contentURL,
                location: "chapter.xhtml",
                contentFingerprint: "fingerprint"
            )
        }
        await fulfillment(of: [probeStarted], timeout: 1)
        probe.cancel()
        await gate.release()

        do {
            _ = try await probe.value
            XCTFail("Cancellation must not become an unavailable cache result")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, received \(error)")
        }
    }

    func testProcessedSectionCacheProbeKeepsNonCancellationFailuresRetryable() async throws {
        enum ExpectedCacheError: Error {
            case failed
        }
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))

        let result = try await probeEbookProcessedSectionCache(
            reader: { _, _, _ in throw ExpectedCacheError.failed },
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentFingerprint: "fingerprint"
        )

        XCTAssertNil(result.payload)
        XCTAssertTrue(result.outcome.hasPrefix("error:"))
    }

    func testSectionProcessingDeduplicationDoesNotCrossHandlerOwners() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let firstGate = EbookTestGate()
        let firstStarted = expectation(description: "first handler processing starts")
        let secondStarted = expectation(description: "second handler processing starts independently")
        let firstHandler = EbookURLSchemeHandler()
        let secondHandler = EbookURLSchemeHandler()

        let firstTask = Task {
            try await firstHandler.processSectionForRequest(key: key) {
                firstStarted.fulfill()
                await firstGate.waitUntilReleased()
                return ebookTestPayload("first-owner")
            }
        }
        await fulfillment(of: [firstStarted], timeout: 1)

        let secondTask = Task {
            try await secondHandler.processSectionForRequest(key: key) {
                secondStarted.fulfill()
                return ebookTestPayload("second-owner")
            }
        }
        await fulfillment(of: [secondStarted], timeout: 1)
        let second = try await secondTask.value
        await firstGate.release()
        let first = try await firstTask.value

        XCTAssertEqual(String(decoding: first.payload.documentHTML, as: UTF8.self), "first-owner")
        XCTAssertEqual(String(decoding: second.payload.documentHTML, as: UTF8.self), "second-owner")
        XCTAssertFalse(first.didCoalesce)
        XCTAssertFalse(second.didCoalesce)
    }

    func testSectionProcessingDeduperProducerInheritsExactProcessingVariantContext() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let variant = EbookProcessingVariant(
            availableDictionaryIDs: ["jmnedict", "jmdict"],
            includeJLPTClasses: true,
            romajiModeEnabled: true
        )
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: variant
        )
        let deduper = EBookSectionProcessingDeduper()

        let result = try await EbookProcessingVariantContext.$current.withValue(variant) {
            try await deduper.process(key: key) {
                XCTAssertEqual(EbookProcessingVariantContext.current, variant)
                return ebookTestPayload("variant-owned")
            }
        }

        XCTAssertEqual(String(decoding: result.payload.documentHTML, as: UTF8.self), "variant-owned")
        XCTAssertFalse(result.didCoalesce)
    }

    func testSectionProcessingDeduperDoesNotCoalesceDifferentProcessingVariants() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let contentData = Data("本文".utf8)
        let firstKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: contentData,
            processingVariant: EbookProcessingVariant(
                availableDictionaryIDs: ["jmdict"],
                includeJLPTClasses: false,
                romajiModeEnabled: false
            )
        )
        let secondKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: contentData,
            processingVariant: EbookProcessingVariant(
                availableDictionaryIDs: ["jmdict", "jmnedict"],
                includeJLPTClasses: true,
                romajiModeEnabled: true
            )
        )
        let firstGate = EbookTestGate()
        let firstStarted = expectation(description: "first variant starts")
        let secondStarted = expectation(description: "second variant starts independently")
        let invocationCounter = EbookTestInvocationCounter()
        let deduper = EBookSectionProcessingDeduper()

        let firstTask = Task {
            try await deduper.process(key: firstKey) {
                await invocationCounter.increment()
                firstStarted.fulfill()
                await firstGate.waitUntilReleased()
                return ebookTestPayload("first-variant")
            }
        }
        await fulfillment(of: [firstStarted], timeout: 1)

        let secondTask = Task {
            try await deduper.process(key: secondKey) {
                await invocationCounter.increment()
                secondStarted.fulfill()
                return ebookTestPayload("second-variant")
            }
        }
        await fulfillment(of: [secondStarted], timeout: 1)
        let secondResult = try await secondTask.value
        await firstGate.release()
        let firstResult = try await firstTask.value

        XCTAssertEqual(String(decoding: firstResult.payload.documentHTML, as: UTF8.self), "first-variant")
        XCTAssertEqual(String(decoding: secondResult.payload.documentHTML, as: UTF8.self), "second-variant")
        XCTAssertFalse(firstResult.didCoalesce)
        XCTAssertFalse(secondResult.didCoalesce)
        let invocationCount = await invocationCounter.count
        XCTAssertEqual(invocationCount, 2)
    }

    func testSectionProcessingDeduperDoesNotRetainCompletedResponses() async throws {
        let contentURL = try XCTUnwrap(URL(string: "ebook://ebook/load/local/test.epub"))
        let key = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "chapter.xhtml",
            contentData: Data("本文".utf8),
            processingVariant: ebookTestProcessingVariant
        )
        let deduper = EBookSectionProcessingDeduper()
        let invocationCounter = EbookTestInvocationCounter()

        let first = try await deduper.process(key: key) {
            await invocationCounter.increment()
            return ebookTestPayload("first")
        }
        let second = try await deduper.process(key: key) {
            await invocationCounter.increment()
            return ebookTestPayload("second")
        }

        XCTAssertEqual(String(decoding: first.payload.documentHTML, as: UTF8.self), "first")
        XCTAssertEqual(String(decoding: second.payload.documentHTML, as: UTF8.self), "second")
        XCTAssertFalse(first.didCoalesce)
        XCTAssertFalse(second.didCoalesce)
        let invocationCount = await invocationCounter.count
        XCTAssertEqual(invocationCount, 2)
    }

    func testCacheWarmerDoesNotPopulateDisplayReadyProcessedTextCache() async throws {
        let writerInvocationCounter = EbookTestInvocationCounter()
        let actor = EBookProcessingActor(
            ebookProcessedTextCacheWriter: { _, _, _, _ in
                await writerInvocationCounter.increment()
            },
            ebookTextProcessor: { _, _, _, _, _, _, _, _, _ in
                ebookTestPayload("<html><body>warmer result</body></html>")
            },
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        _ = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/chapter.xhtml",
            text: "<html><body>raw</body></html>",
            isCacheWarmer: true
        )

        let writerInvocationCount = await writerInvocationCounter.count
        XCTAssertEqual(writerInvocationCount, 0)
    }

    func testForegroundProcessingPopulatesDisplayReadyProcessedTextCache() async throws {
        let writerCalled = expectation(description: "display-ready cache writer runs")
        let canonicalJSON = #"{"v":\#(ReaderCompactSegmentSidecarSchema.currentVersion),"t":{"j":[],"n":[],"s":[],"ns":[],"p":[],"h":["h"],"x":["foreground result"],"sid":["s"],"pid":["p"]},"s":[["!m",0,null,null,null,null,null,null,0,0,0]]}"#
        let processedHTML = "<html><body><m-c pid=\"p\"><m-s sid=\"s\" o=\"true\"><m-m id=\"m\">foreground result</m-m></m-s></m-c><script id=\"mnb-segment-metadata\">\(canonicalJSON)</script></body></html>"
        let actor = EBookProcessingActor(
            ebookProcessedTextCacheWriter: { _, _, _, payload in
                XCTAssertTrue(payload.isAuthoritativelyProcessed)
                XCTAssertTrue(String(decoding: payload.documentHTML, as: UTF8.self).contains("foreground result"))
                XCTAssertEqual(String(decoding: payload.segmentSidecar, as: UTF8.self), canonicalJSON)
                writerCalled.fulfill()
            },
            ebookTextProcessor: { _, _, _, _, _, _, _, _, _ in
                let split = try XCTUnwrap(
                    splitCanonicalReaderSegmentSidecar(from: Array(processedHTML.utf8))
                )
                return EbookProcessedSectionPayload.readerProcessingFixture(
                    sourceDocumentHTML: Data(processedHTML.utf8),
                    documentHTML: split.documentHTML,
                    segmentSidecar: split.segmentSidecar
                )
            },
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        _ = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/chapter.xhtml",
            text: "<html><body>raw</body></html>",
            isCacheWarmer: false
        )

        await fulfillment(of: [writerCalled], timeout: 1)
    }

    func testForegroundProcessingDoesNotCacheNonAuthoritativeFallback() async throws {
        let writerInvocationCounter = EbookTestInvocationCounter()
        let actor = EBookProcessingActor(
            ebookProcessedTextCacheWriter: { _, _, _, _ in
                await writerInvocationCounter.increment()
            },
            ebookTextProcessor: { _, _, text, _, _, _, _, _, _ in
                ebookTestPayload(text, isAuthoritativelyProcessed: false)
            },
            processReadabilityContent: nil,
            processHTMLDocument: nil,
            processHTMLBytes: nil,
            processHTML: nil
        )

        let result = try await actor.process(
            contentURL: URL(string: "ebook://ebook/load/local/Books/test.epub")!,
            location: "item/xhtml/chapter.xhtml",
            text: "<html><body>raw fallback</body></html>",
            isCacheWarmer: false
        )

        XCTAssertFalse(result.isAuthoritativelyProcessed)
        let writerInvocationCount = await writerInvocationCounter.count
        XCTAssertEqual(writerInvocationCount, 0)
    }

    func testCompletionProofAcceptsHeadStyleAndPreservesIsolatedVerification() throws {
        let docHTML = """
        <!doctype html><html><head><meta charset="utf-8"><style>body { writing-mode: vertical-rl; }</style></head><body><m-c pid="p"><m-s sid="s" o="true"><m-m id="m">本文</m-m></m-s></m-c></body></html>
        """
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h"], "x": ["本文"], "sid": ["s"], "pid": ["p"],
            ] as [String: Any],
            "s": [currentSchemaBaseTuple],
        ])
        let payload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: docHTML)
            .complete(documentHTML: Data(docHTML.utf8), segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
        let rendered = String(decoding: payload.documentHTML, as: UTF8.self)
        XCTAssertTrue(rendered.contains("<style>body { writing-mode: vertical-rl; }</style>"))
    }

    func testCompletionProofDataNodeFastHashMatchesParsedFragmentWithMixedRuby() throws {
        // First paragraph uses generated ruby + HTML entities (hits fast DataNode scanner);
        // second paragraph starts with plain text then a source <ruby> (triggers atomic fallback
        // to SwiftSoup fragment parsing without duplicating earlier bytes in the SHA-256 hasher).
        let p1Raw = "<m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"m1\"><ruby class=\"mnb-gen\">漢<rt>かん</rt></ruby>&amp;&lt;&gt;&quot;&#39;</m-m></m-s></m-c>"
        let p2Raw = "<m-c pid=\"p2\"><m-s sid=\"s2\" o=\"true\"><m-m id=\"m2\">空の<ruby>陽菜<rt>ひな</rt></ruby></m-m></m-s></m-c>"
        let doc = try SwiftSoup.parse("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><p></p><p></p></body></html>")
        doc.outputSettings().prettyPrint(pretty: false)
        let paragraphs = try doc.select("p")
        try paragraphs[0].appendChild(DataNode(Array(p1Raw.utf8), doc.getBaseUriUTF8()))
        try paragraphs[1].appendChild(DataNode(Array(p2Raw.utf8), doc.getBaseUriUTF8()))

        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: doc))
        let serializedHTML = Data(try doc.outerHtmlUTF8())
        let reparsedDoc = try SwiftSoup.parse(String(decoding: serializedHTML, as: UTF8.self))
        XCTAssertEqual(
            readerVisibleSourceTextDigest(doc),
            readerVisibleSourceTextDigest(reparsedDoc)
        )
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1", "h2"],
                "x": ["漢&<>\"'", "空の陽菜"],
                "sid": ["s1", "s2"],
                "pid": ["p1", "p2"],
            ] as [String: Any],
            "s": [
                ["!m1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
                ["!m2", 1, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 1, 1, 1],
            ],
        ])
        let payload = proof.complete(documentHTML: serializedHTML, segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
    }

    func testCompletionProofDataNodeFastHashHandlesEntitiesSourceRubyAndNestedFallback() throws {
        // p1: source <ruby> with <rp>/<rt> + &nbsp; + decimal/hex numeric entities (fast path)
        // p2: nested <ruby> preceded by text (atomic fallback to SwiftSoup without duplicating prefix bytes)
        let p1Raw = "<m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"m1\"><ruby class=\"mnb-src\">陽菜<rp>(</rp><rt>ひな</rt><rp>)</rp></ruby>&nbsp;&#12288;&#x3000;</m-m></m-s></m-c>"
        let p2Raw = "<m-c pid=\"p2\"><m-s sid=\"s2\" o=\"true\"><m-m id=\"m2\">前<ruby>外<ruby>内<rt>うち</rt></ruby><rt>そと</rt></ruby></m-m></m-s></m-c>"
        let doc = try SwiftSoup.parse("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><p></p><p></p></body></html>")
        doc.outputSettings().prettyPrint(pretty: false)
        let paragraphs = try doc.select("p")
        try paragraphs[0].appendChild(DataNode(Array(p1Raw.utf8), doc.getBaseUriUTF8()))
        try paragraphs[1].appendChild(DataNode(Array(p2Raw.utf8), doc.getBaseUriUTF8()))

        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: doc))
        let serializedHTML = Data(try doc.outerHtmlUTF8())
        let reparsedDoc = try SwiftSoup.parse(String(decoding: serializedHTML, as: UTF8.self))
        XCTAssertEqual(
            readerVisibleSourceTextDigest(doc),
            readerVisibleSourceTextDigest(reparsedDoc)
        )
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1", "h2"],
                "x": ["陽菜\u{00A0}\u{3000}\u{3000}", "前外内"],
                "sid": ["s1", "s2"],
                "pid": ["p1", "p2"],
            ] as [String: Any],
            "s": [
                ["!m1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
                ["!m2", 1, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 1, 1, 1],
            ],
        ])
        let payload = proof.complete(documentHTML: serializedHTML, segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
    }

    func testCompletionProofDataNodeFastHashMatchesSwiftSoupForEdgeRubyAttributesAndSelfClosingTags() throws {
        // p1: class="not-mnb-gen" and data-mnb-generated="false" are SOURCE ruby (not generated).
        // p2: class="extra mnb-gen" is generated ruby; self-closing <rt/> falls back to SwiftSoup.
        let p1Raw = "<m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"m1\"><ruby class=\"not-mnb-gen\">漢<rt>かん</rt></ruby><ruby data-mnb-generated=\"false\">海<rt>うみ</rt></ruby></m-m></m-s></m-c>"
        let p2Raw = "<m-c pid=\"p2\"><m-s sid=\"s2\" o=\"true\"><m-m id=\"m2\"><ruby class=\"extra mnb-gen\">山<rt>やま</rt></ruby><ruby class=\"mnb-gen\">森<rt/>もり</ruby></m-m></m-s></m-c>"
        let doc = try SwiftSoup.parse("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><p></p><p></p></body></html>")
        doc.outputSettings().prettyPrint(pretty: false)
        let paragraphs = try doc.select("p")
        try paragraphs[0].appendChild(DataNode(Array(p1Raw.utf8), doc.getBaseUriUTF8()))
        try paragraphs[1].appendChild(DataNode(Array(p2Raw.utf8), doc.getBaseUriUTF8()))

        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: doc))
        let serializedHTML = Data(try doc.outerHtmlUTF8())
        let reparsedDoc = try SwiftSoup.parse(String(decoding: serializedHTML, as: UTF8.self))
        XCTAssertEqual(
            readerVisibleSourceTextDigest(doc),
            readerVisibleSourceTextDigest(reparsedDoc)
        )
        // Prove class="not-mnb-gen" and data-mnb-generated="false" were NOT misclassified as generated ruby.
        let generatedDoc = try SwiftSoup.parse(
            "<!doctype html><html><head><meta charset=\"utf-8\"></head><body><p><m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"m1\"><ruby class=\"mnb-gen\">漢<rt>かん</rt></ruby><ruby data-mnb-generated=\"true\">海<rt>うみ</rt></ruby></m-m></m-s></m-c></p><p><m-c pid=\"p2\"><m-s sid=\"s2\" o=\"true\"><m-m id=\"m2\"><ruby class=\"extra mnb-gen\">山<rt>やま</rt></ruby><ruby class=\"mnb-gen\">森<rt/>もり</ruby></m-m></m-s></m-c></p></body></html>"
        )
        XCTAssertNotEqual(
            readerVisibleSourceTextDigest(doc),
            readerVisibleSourceTextDigest(generatedDoc)
        )
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1", "h2"],
                "x": ["漢海", "山森もり"],
                "sid": ["s1", "s2"],
                "pid": ["p1", "p2"],
            ] as [String: Any],
            "s": [
                ["!m1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
                ["!m2", 1, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 1, 1, 1],
            ],
        ])
        let payload = proof.complete(documentHTML: serializedHTML, segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
    }

    func testFastUTF8ProofCompleteMatchesDeepSwiftSoupOracleAcrossRealisticChapterHTML() throws {
        // Exercises fastInspectProcessedDocumentHTML with XML PI, DOCTYPE, <head> style/link/meta,
        // generated & source <ruby>, HTML entities, void <br/>, and trailing whitespace after </body>.
        let chapterHTML = """
        <?xml version='1.0' encoding='utf-8'?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" class="vrtl">
        <head>
        <meta charset="utf-8"/>
        <title>第一章</title>
        <link rel="stylesheet" href="style.css"/>
        <style>html { writing-mode: vertical-rl; }</style>
        </head>
        <body>
        <div class="main">
        <p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1"><ruby class="mnb-gen">天気<rt>てんき</rt></ruby></m-m><m-m id="_m1x2">の&amp;<ruby><rb>諦</rb><rt>あきら</rt></ruby></m-m></m-s></m-c><br/></p>
        <p><m-c pid="p2"><m-s sid="s2" o="true"><m-m id="_m2x1">空&#x3000;&lt;青&gt;</m-m></m-s></m-c></p>
        </div>
        <script id="mnb-segment-metadata-aggregate" type="application/json">{"c":3,"s":["s1","s2"]}</script>
        </body>
        </html>
        """
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1", "h2", "h3"],
                "x": ["天気", "の&諦", "空\u{3000}<青>"],
                "sid": ["s1", "s2"],
                "pid": ["p1", "p2"],
            ] as [String: Any],
            "s": [
                ["~1x1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
                ["~1x2", 1, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 1, 0, 0],
                ["~2x1", 2, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 2, 1, 1],
            ],
        ])
        let payload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: chapterHTML)
            .complete(documentHTML: Data(chapterHTML.utf8), segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload))
        // Round-trip through cache decode so `deeplyValidatesEbookProcessedSectionPayload`
        // independently re-parses the entire document with SwiftSoup and verifies every digest & segment.
        let encoded = encodedEbookProcessedSectionCacheValue(payload)
        let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(encoded))
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
    }

    func testFastUTF8ProofCompleteHandlesXMLParsedChapterWithTrailingNewlinesAfterBody() throws {
        // Real EPUB XHTML sections are parsed with Parser.xmlParser() and end with </body>\n</html>\n.
        // Verify fast proof completion produces an authoritative payload whose coverageDigest
        // passes full SwiftSoup re-parsing via decodedEbookProcessedSectionCacheValue.
        let xmlChapterHTML = "<?xml version='1.0' encoding='utf-8'?>\n"
            + "<html xmlns=\"http://www.w3.org/1999/xhtml\" xml:lang=\"ja\">\n"
            + "<head><title>c1</title><meta charset=\"utf-8\"/></head>\n"
            + "<body class=\"class1\">\n"
            + "<p><m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"_m1x1\">天気</m-m></m-s></m-c></p>\n"
            + "<script id=\"mnb-segment-metadata-aggregate\" type=\"application/json\">{\"c\":1}</script>"
            + "</body>\n</html>\n"
        let xmlDoc = try SwiftSoup.parse(xmlChapterHTML, "", SwiftSoup.Parser.xmlParser())
        let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: xmlDoc))
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1"],
                "x": ["天気"],
                "sid": ["s1"],
                "pid": ["p1"],
            ] as [String: Any],
            "s": [
                ["~1x1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
            ],
        ])
        let payload = proof.complete(documentHTML: Data(xmlChapterHTML.utf8), segmentSidecar: sidecar)
        XCTAssertTrue(payload.isAuthoritativelyProcessed)
        let encoded = encodedEbookProcessedSectionCacheValue(payload)
        let restored = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(encoded))
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(restored))
    }

    func testFastInspectMatchesSwiftSoupCoverageDigestForAggregateScriptAndHTML5BlockClosingP() throws {
        // Putting an HTML comment in <head> forces fastInspectProcessedDocumentHTML to bail out
        // and use SwiftSoup, while <body> is byte-identical. Both paths must produce the exact
        // same data-mnb-reader-coverage-digest for <script id="mnb-segment-metadata-aggregate">
        // and for HTML5 <p>-closing elements like <details>.
        let bodyMarkup = "<body class=\"class1\">\n"
            + "<p><m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"_m1x1\">天気</m-m></m-s></m-c></p>\n"
            + "<p><details><summary>note</summary></details></p>\n"
            + "<script id=\"mnb-segment-metadata-aggregate\" type=\"application/json\">{\"c\":1}</script>"
            + "</body>\n</html>\n"
        let fastHTML = "<!DOCTYPE html><html><head><title>c1</title></head>\n" + bodyMarkup
        let swiftSoupHTML = "<!DOCTYPE html><html><head><!-- force-swiftsoup --><title>c1</title></head>\n" + bodyMarkup
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1"],
                "x": ["天気"],
                "sid": ["s1"],
                "pid": ["p1"],
            ] as [String: Any],
            "s": [
                ["~1x1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
            ],
        ])

        let fastPayload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: fastHTML)
            .complete(documentHTML: Data(fastHTML.utf8), segmentSidecar: sidecar)
        let swiftSoupPayload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: swiftSoupHTML)
            .complete(documentHTML: Data(swiftSoupHTML.utf8), segmentSidecar: sidecar)
        XCTAssertTrue(fastPayload.isAuthoritativelyProcessed)
        XCTAssertTrue(swiftSoupPayload.isAuthoritativelyProcessed)

        let fastDoc = try SwiftSoup.parse(String(decoding: fastPayload.documentHTML, as: UTF8.self))
        let swiftSoupDoc = try SwiftSoup.parse(String(decoding: swiftSoupPayload.documentHTML, as: UTF8.self))
        let markerSelector = "meta[name=mnb-pretransformed-ebook-sidecar]"
        let fastDigest = try fastDoc.select(markerSelector).first()?.attr("data-mnb-reader-coverage-digest")
        let swiftSoupDigest = try swiftSoupDoc.select(markerSelector).first()?.attr("data-mnb-reader-coverage-digest")
        let scriptChild = try fastDoc.select("script#mnb-segment-metadata-aggregate").first()?.getChildNodes().first
        XCTAssertNotNil(fastDigest)
        XCTAssertEqual(
            fastDigest,
            swiftSoupDigest,
            "Mismatch between fast and SwiftSoup coverageDigest (scriptChild=\(String(describing: scriptChild.map { type(of: $0) })))"
        )

        // Also test a clean chapter WITHOUT <details> so fastInspectProcessedDocumentHTML stays on the fast path.
        let cleanBody = "<body class=\"class1\">\n"
            + "<p><m-c pid=\"p1\"><m-s sid=\"s1\" o=\"true\"><m-m id=\"_m1x1\">天気</m-m></m-s></m-c></p>\n"
            + "<script id=\"mnb-segment-metadata-aggregate\" type=\"application/json\">{\"c\":1}</script>"
            + "</body></html>"
        let cleanFastHTML = "<!DOCTYPE html><html><head><title>c1</title></head>\n" + cleanBody
        let cleanSwiftSoupHTML = "<!DOCTYPE html><html><head><!-- force-swiftsoup --><title>c1</title></head>\n" + cleanBody
        let cleanFastPayload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: cleanFastHTML)
            .complete(documentHTML: Data(cleanFastHTML.utf8), segmentSidecar: sidecar)
        let cleanSwiftSoupPayload = EbookReaderProcessingCompletionProof.forTesting(sourceHTML: cleanSwiftSoupHTML)
            .complete(documentHTML: Data(cleanSwiftSoupHTML.utf8), segmentSidecar: sidecar)
        let cleanFastDoc = try SwiftSoup.parse(String(decoding: cleanFastPayload.documentHTML, as: UTF8.self))
        let cleanSwiftSoupDoc = try SwiftSoup.parse(String(decoding: cleanSwiftSoupPayload.documentHTML, as: UTF8.self))
        let cleanFastDigest = try cleanFastDoc.select(markerSelector).first()?.attr("data-mnb-reader-coverage-digest")
        let cleanSwiftSoupDigest = try cleanSwiftSoupDoc.select(markerSelector).first()?.attr("data-mnb-reader-coverage-digest")
        let cleanScriptChild = try cleanFastDoc.select("script#mnb-segment-metadata-aggregate").first()?.getChildNodes().first
        XCTAssertEqual(
            cleanFastDigest,
            cleanSwiftSoupDigest,
            "Clean fast vs SwiftSoup digest mismatch (scriptChild=\(String(describing: cleanScriptChild.map { type(of: $0) })))"
        )
        let roundTripped = try XCTUnwrap(
            decodedEbookProcessedSectionCacheValue(encodedEbookProcessedSectionCacheValue(cleanFastPayload))
        )
        XCTAssertTrue(ebookProcessedSectionPayloadHasDurableSegmentIdentities(roundTripped))
    }

    func testFastInspectRejectsUppercaseXMLAttributeNamesAndMatchesSwiftSoupOracle() throws {
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1"],
                "x": ["天気"],
                "sid": ["s1"],
                "pid": ["p1"],
            ] as [String: Any],
            "s": [
                ["~1x1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
            ],
        ])

        let validXMLChapter = """
        <?xml version='1.0' encoding='utf-8'?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>c1</title><meta charset="utf-8"/></head>
        <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1"><ruby class="mnb-gen">天気<rt>てんき</rt></ruby></m-m></m-s></m-c></p></body>
        </html>
        """
        XCTAssertTrue(
            fastInspectProcessedDocumentHTMLDidMatchForTesting(Data(validXMLChapter.utf8)),
            "Lowercase XML attributes must remain on the fast path"
        )

        let uppercaseCases: [(label: String, html: String)] = [
            (
                "ID",
                """
                <?xml version='1.0' encoding='utf-8'?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                <head><title>c1</title><meta charset="utf-8"/></head>
                <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m ID="_m1x1">天気</m-m></m-s></m-c></p></body>
                </html>
                """
            ),
            (
                "SID",
                """
                <?xml version='1.0' encoding='utf-8'?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                <head><title>c1</title><meta charset="utf-8"/></head>
                <body><p><m-c pid="p1"><m-s SID="s1" o="true"><m-m id="_m1x1">天気</m-m></m-s></m-c></p></body>
                </html>
                """
            ),
            (
                "NAME",
                """
                <?xml version='1.0' encoding='utf-8'?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                <head><title>c1</title><meta NAME="mnb-pretransformed-ebook-sidecar" content="1"/></head>
                <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1">天気</m-m></m-s></m-c></p></body>
                </html>
                """
            ),
            (
                "CLASS",
                """
                <?xml version='1.0' encoding='utf-8'?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                <head><title>c1</title><meta charset="utf-8"/></head>
                <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1"><ruby CLASS="mnb-gen">天気<rt>てんき</rt></ruby></m-m></m-s></m-c></p></body>
                </html>
                """
            ),
            (
                "DATA-MNB-GENERATED",
                """
                <?xml version='1.0' encoding='utf-8'?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                <head><title>c1</title><meta charset="utf-8"/></head>
                <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1"><ruby DATA-MNB-GENERATED="true">天気<rt>てんき</rt></ruby></m-m></m-s></m-c></p></body>
                </html>
                """
            ),
        ]

        for testCase in uppercaseCases {
            let xmlData = Data(testCase.html.utf8)
            XCTAssertFalse(
                fastInspectProcessedDocumentHTMLDidMatchForTesting(xmlData),
                "XML mode must bail out to SwiftSoup for uppercase \(testCase.label) attribute"
            )
            // Verify end-to-end proof completion matches SwiftSoup's case-sensitive XML parser oracle.
            let oracleHTML = testCase.html.replacingOccurrences(of: "<head>", with: "<head><!-- force-swiftsoup -->")
            let xmlDoc = try SwiftSoup.parse(testCase.html, "", SwiftSoup.Parser.xmlParser())
            let oracleDoc = try SwiftSoup.parse(oracleHTML, "", SwiftSoup.Parser.xmlParser())
            let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: xmlDoc))
            let oracleProof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: oracleDoc))
            let payload = proof.complete(documentHTML: xmlData, segmentSidecar: sidecar)
            let oraclePayload = oracleProof.complete(documentHTML: Data(oracleHTML.utf8), segmentSidecar: sidecar)
            XCTAssertEqual(
                payload.isAuthoritativelyProcessed,
                oraclePayload.isAuthoritativelyProcessed,
                "Uppercase XML attribute \(testCase.label) must match SwiftSoup XML oracle"
            )
        }
    }

    func testInitialSectionUsesExactXMLIdentifiers() {
        func resolve(_ id: String, restore: ReaderContentEbookInitialRestore? = nil) -> String? {
            let opf = """
            <package><manifest>
              <item id="caf&#xE9;" href="first.xhtml"/>
              <item id="cafe&#x301;" href="second.xhtml"/>
            </manifest><spine>
              <itemref idref="\(id)"/><itemref idref="cafe&#x301;"/>
            </spine></package>
            """
            return EbookOPFSpineResolver.resolveInitialSectionSubpath(
                readEntry: { _ in Data(opf.utf8) }, packageDocumentPath: "OPS/book.opf",
                initialRestore: restore)
        }
        XCTAssertEqual(resolve("caf\u{e9}"), "OPS/first.xhtml")
        XCTAssertEqual(resolve("caf\u{e9}", restore: .init(cfi: "epubcfi(/6/4!/4/2)",
                                                           fractionalCompletion: nil)), "OPS/second.xhtml")
        XCTAssertNil(resolve("unknown"))
    }

    func testSectionProcessingKeepsByteDistinctLocationsSeparate() {
        func key(_ location: String) -> EBookSectionProcessingRequestKey {
            EBookSectionProcessingRequestKey(
                contentURL: URL(string: "ebook://ebook/load/local/book.epub")!,
                location: location, contentData: Data("identical bytes".utf8),
                processingVariant: ebookTestProcessingVariant)
        }
        XCTAssertEqual(key("OPS/caf\u{e9}.xhtml"), key("OPS/caf\u{e9}.xhtml"))
        XCTAssertNotEqual(key("OPS/caf\u{e9}.xhtml"), key("OPS/cafe\u{301}.xhtml"))
    }

    func testParseOPFManifestAndSpineHandlesCommentsCDATASelfClosingAndEntities() throws {
        let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf">
          <!-- don't let apostrophes or <item id="fake" href="bad.xhtml"/> or </spine> break parsing -->
          <manifest/>
          <manifest>
            <![CDATA[<item id="cdata" href="bad2.xhtml"/>]]>
            <item id="c1" href="text/ch1&amp;2&#x26;3.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <!-- <itemref idref="fake"/> </spine> -->
            <itemref idref="c1" linear="no"/>
            <itemref idref="c2"/>
          </spine>
        </package>
        """
        let parsed = try XCTUnwrap(EbookURLSchemeHandler.parseOPFManifestAndSpine(opf))
        XCTAssertNil(parsed.manifestHrefByID["fake"])
        XCTAssertNil(parsed.manifestHrefByID["cdata"])
        XCTAssertEqual(parsed.manifestHrefByID["c1"], "text/ch1&2&3.xhtml")
        XCTAssertEqual(parsed.manifestHrefByID["c2"], "text/ch2.xhtml")
        XCTAssertEqual(parsed.spineItems.map(\.idref), ["c1", "c2"])
        XCTAssertEqual(parsed.spineItems.map(\.isLinear), [false, true])

        let emptySpineOPF = "<package><manifest><item id=\"c1\" href=\"a.xhtml\"/></manifest><spine/><itemref idref=\"ghost\"/></package>"
        let parsedEmpty = try XCTUnwrap(EbookURLSchemeHandler.parseOPFManifestAndSpine(emptySpineOPF))
        XCTAssertTrue(parsedEmpty.spineItems.isEmpty)

        let spineBeforeManifestOPF = """
        <package xmlns="http://www.idpf.org/2007/opf">
          <spine>
            <itemref idref="c1"/>
          </spine>
          <manifest>
            <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
        </package>
        """
        let parsedReordered = try XCTUnwrap(EbookURLSchemeHandler.parseOPFManifestAndSpine(spineBeforeManifestOPF))
        XCTAssertEqual(parsedReordered.manifestHrefByID["c1"], "text/ch1.xhtml")
        XCTAssertEqual(parsedReordered.spineItems.map(\.idref), ["c1"])

        let selfClosingManifestOPF = "<package><manifest/><spine><itemref idref=\"c1\"/></spine></package>"
        let parsedSelfClosingManifest = try XCTUnwrap(EbookURLSchemeHandler.parseOPFManifestAndSpine(selfClosingManifestOPF))
        XCTAssertTrue(parsedSelfClosingManifest.manifestHrefByID.isEmpty)
        XCTAssertEqual(parsedSelfClosingManifest.spineItems.map(\.idref), ["c1"])
    }

    func testResolveOPFRelativeHrefHandlesQueriesLeadingSlashAndPercentEncoding() {
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("Text/ch1.xhtml?v=2#sec1", relativeTo: "OEBPS/content.opf"),
            "OEBPS/Text/ch1.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("Text/ch1.xhtml", relativeTo: "./OEBPS/content.opf"),
            "OEBPS/Text/ch1.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("../../../../ch1.xhtml", relativeTo: "OEBPS/Text/content.opf"),
            "ch1.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("/OEBPS/Text/ch1.xhtml", relativeTo: "OEBPS/content.opf"),
            "OEBPS/Text/ch1.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("../Shared/ch%201%3F%23.xhtml?query=1#frag", relativeTo: "OEBPS/Text/content.opf"),
            "OEBPS/Shared/ch 1?#.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref("Text/%2e%2e/ch1.xhtml", relativeTo: "OEBPS/content.opf"),
            "OEBPS/Text/../ch1.xhtml"
        )
    }

    func testParseSpineIndexAnchorsToEPUBCFISpinePrefix() {
        XCTAssertEqual(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "epubcfi(/6/2[cover]!/4/2)"), 0)
        XCTAssertEqual(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "epubcfi(/6/4[chap1]!/4/6/2)"), 1)
        XCTAssertEqual(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:1:9:43"), 1)
        XCTAssertEqual(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:0:0:1"), 0)
        XCTAssertNil(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:1:9:0"))
        XCTAssertNil(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:-1:0:5"))
        for fields in [":1:2", "0::2", "0:0:", "1:2:2", "1:9:3", "+1:0:2", "0:-0:2",
                       "0:0:+2", "1.5:0:2", "0:0:1e3", "9007199254740992:0:1", "0:0:9007199254740992"] {
            XCTAssertNil(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:\(fields)"), fields)
        }
        XCTAssertEqual(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "mnb-loc-v1:2:2:3"), 2)
        XCTAssertNil(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "epubcfi(/4/6/2)"))
        XCTAssertNil(EbookURLSchemeHandler.parseSpineIndex(fromEPUBCFI: "epubcfi(/6/3!/4/2)"))
    }

    func testAuthoritativeSectionRequestCancelsMismatchedSpeculativePrewarm() async throws {
        let deduper = EBookSectionProcessingDeduper()
        let contentURL = URL(string: "ebook://ebook/load/icloud/Books/test.epub")!
        let sourceData = Data("<html/>".utf8)
        let speculativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: EbookProcessingVariant(
                availableDictionaryIDs: ["jmdict"],
                includeJLPTClasses: false,
                romajiModeEnabled: false
            )
        )
        let authoritativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: EbookProcessingVariant(
                availableDictionaryIDs: ["jmdict"],
                includeJLPTClasses: true,
                romajiModeEnabled: false
            )
        )

        let startedExpectation = expectation(description: "speculative prewarm started")
        let cancelledExpectation = expectation(description: "speculative prewarm cancelled")
        let speculativeTask = Task {
            try await deduper.process(key: speculativeKey, isSpeculative: true) {
                startedExpectation.fulfill()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return EbookProcessedSectionPayload(
                        documentHTML: Data("<speculative/>".utf8),
                        segmentSidecar: Data()
                    )
                } onCancel: {
                    cancelledExpectation.fulfill()
                }
            }
        }

        await fulfillment(of: [startedExpectation], timeout: 2.0)

        let authoritativeResult = try await deduper.process(key: authoritativeKey, isSpeculative: false) {
            EbookProcessedSectionPayload(
                documentHTML: Data("<authoritative/>".utf8),
                segmentSidecar: Data()
            )
        }
        XCTAssertFalse(authoritativeResult.didCoalesce)
        XCTAssertEqual(authoritativeResult.payload.documentHTML, Data("<authoritative/>".utf8))

        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        do {
            _ = try await speculativeTask.value
            XCTFail("Expected mismatched speculative prewarm to be cancelled")
        } catch is CancellationError {
            // Expected.
        }
    }

    func testAuthoritativeSectionRequestCancelsSpeculativePrewarmForDifferentLocation() async throws {
        let deduper = EBookSectionProcessingDeduper()
        let contentURL = URL(string: "ebook://ebook/load/icloud/Books/test.epub")!
        let sourceData = Data("<html/>".utf8)
        let variant = EbookProcessingVariant(
            availableDictionaryIDs: ["jmdict"],
            includeJLPTClasses: true,
            romajiModeEnabled: false
        )
        let speculativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0002.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )
        let authoritativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )

        let startedExpectation = expectation(description: "different-location speculative prewarm started")
        let cancelledExpectation = expectation(description: "different-location speculative prewarm cancelled")
        let speculativeTask = Task {
            try await deduper.process(key: speculativeKey, isSpeculative: true) {
                startedExpectation.fulfill()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return EbookProcessedSectionPayload(
                        documentHTML: Data("<speculative-other/>".utf8),
                        segmentSidecar: Data()
                    )
                } onCancel: {
                    cancelledExpectation.fulfill()
                }
            }
        }

        await fulfillment(of: [startedExpectation], timeout: 2.0)

        let authoritativeResult = try await deduper.process(key: authoritativeKey, isSpeculative: false) {
            EbookProcessedSectionPayload(
                documentHTML: Data("<authoritative/>".utf8),
                segmentSidecar: Data()
            )
        }
        XCTAssertFalse(authoritativeResult.didCoalesce)
        XCTAssertEqual(authoritativeResult.payload.documentHTML, Data("<authoritative/>".utf8))

        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        do {
            _ = try await speculativeTask.value
            XCTFail("Expected different-location speculative prewarm to be cancelled")
        } catch is CancellationError {
            // Expected.
        }
    }

    func testSpeculativePrewarmForDifferentLocationYieldsWhileAuthoritativeInFlight() async throws {
        actor Gate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func open() {
                opened = true
                let toResume = waiters
                waiters.removeAll()
                for waiter in toResume { waiter.resume() }
            }
        }

        let deduper = EBookSectionProcessingDeduper()
        let contentURL = URL(string: "ebook://ebook/load/icloud/Books/test.epub")!
        let sourceData = Data("<html/>".utf8)
        let variant = EbookProcessingVariant(
            availableDictionaryIDs: ["jmdict"],
            includeJLPTClasses: true,
            romajiModeEnabled: false
        )
        let authoritativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )
        let speculativeKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0002.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )

        let startedExpectation = expectation(description: "authoritative request started")
        let gate = Gate()
        let authoritativeTask = Task {
            try await deduper.process(key: authoritativeKey, isSpeculative: false) {
                startedExpectation.fulfill()
                await gate.wait()
                return EbookProcessedSectionPayload(
                    documentHTML: Data("<authoritative/>".utf8),
                    segmentSidecar: Data()
                )
            }
        }

        await fulfillment(of: [startedExpectation], timeout: 2.0)

        do {
            _ = try await deduper.process(key: speculativeKey, isSpeculative: true) {
                XCTFail("Expected speculative prewarm body not to run while authoritative is in flight")
                return EbookProcessedSectionPayload(
                    documentHTML: Data("<speculative-other/>".utf8),
                    segmentSidecar: Data()
                )
            }
            XCTFail("Expected speculative prewarm for different location to yield while authoritative is in flight")
        } catch is CancellationError {
            // Expected.
        }

        await gate.open()
        let authoritativeResult = try await authoritativeTask.value
        XCTAssertEqual(authoritativeResult.payload.documentHTML, Data("<authoritative/>".utf8))
    }

    func testAuthoritativeCoalesceCancelsSiblingSpeculativePrewarmForSameBook() async throws {
        actor Gate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func open() {
                opened = true
                let toResume = waiters
                waiters.removeAll()
                for waiter in toResume { waiter.resume() }
            }
        }

        let deduper = EBookSectionProcessingDeduper()
        let contentURL = URL(string: "ebook://ebook/load/icloud/Books/test.epub")!
        let sourceData = Data("<html/>".utf8)
        let variant = EbookProcessingVariant(
            availableDictionaryIDs: ["jmdict"],
            includeJLPTClasses: true,
            romajiModeEnabled: false
        )
        let sectionAKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )
        let sectionBKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0002.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )

        let sectionAStarted = expectation(description: "speculative section A started")
        let sectionBStarted = expectation(description: "speculative section B started")
        let sectionBCancelled = expectation(description: "speculative section B cancelled")
        let gateA = Gate()

        let speculativeATask = Task {
            try await deduper.process(key: sectionAKey, isSpeculative: true) {
                sectionAStarted.fulfill()
                await gateA.wait()
                return EbookProcessedSectionPayload(
                    documentHTML: Data("<section-a/>".utf8),
                    segmentSidecar: Data()
                )
            }
        }
        let speculativeBTask = Task {
            try await deduper.process(key: sectionBKey, isSpeculative: true) {
                sectionBStarted.fulfill()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return EbookProcessedSectionPayload(
                        documentHTML: Data("<section-b/>".utf8),
                        segmentSidecar: Data()
                    )
                } onCancel: {
                    sectionBCancelled.fulfill()
                }
            }
        }

        await fulfillment(of: [sectionAStarted, sectionBStarted], timeout: 2.0)

        let authoritativeATask = Task {
            try await deduper.process(key: sectionAKey, isSpeculative: false) {
                XCTFail("Expected authoritative request for section A to coalesce with speculative A")
                return EbookProcessedSectionPayload(
                    documentHTML: Data("<unexpected/>".utf8),
                    segmentSidecar: Data()
                )
            }
        }

        await fulfillment(of: [sectionBCancelled], timeout: 2.0)
        do {
            _ = try await speculativeBTask.value
            XCTFail("Expected sibling speculative prewarm for section B to be cancelled when authoritative coalesces on A")
        } catch is CancellationError {
            // Expected.
        }

        await gateA.open()
        let authoritativeResult = try await authoritativeATask.value
        XCTAssertTrue(authoritativeResult.didCoalesce)
        XCTAssertEqual(authoritativeResult.payload.documentHTML, Data("<section-a/>".utf8))
        _ = try await speculativeATask.value
    }

    func testCancellingCoalescedAuthoritativeWaiterRestoresSpeculativeStatusForSiblingCancellation() async throws {
        let deduper = EBookSectionProcessingDeduper()
        let contentURL = URL(string: "ebook://ebook/load/icloud/Books/test.epub")!
        let sourceData = Data("<html/>".utf8)
        let variant = EbookProcessingVariant(
            availableDictionaryIDs: ["jmdict"],
            includeJLPTClasses: true,
            romajiModeEnabled: false
        )
        let sectionAKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0001.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )
        let sectionBKey = EBookSectionProcessingRequestKey(
            contentURL: contentURL,
            location: "item/xhtml/0002.xhtml",
            contentData: sourceData,
            processingVariant: variant
        )

        let sectionAStarted = expectation(description: "speculative section A started")
        let sectionACancelled = expectation(description: "speculative section A cancelled after authoritative waiter cancels")

        let speculativeATask = Task {
            try await deduper.process(key: sectionAKey, isSpeculative: true) {
                sectionAStarted.fulfill()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return EbookProcessedSectionPayload(
                        documentHTML: Data("<section-a/>".utf8),
                        segmentSidecar: Data()
                    )
                } onCancel: {
                    sectionACancelled.fulfill()
                }
            }
        }
        await fulfillment(of: [sectionAStarted], timeout: 2.0)

        let authoritativeATask = Task {
            try await deduper.process(key: sectionAKey, isSpeculative: false) {
                XCTFail("Expected authoritative request for section A to coalesce with speculative A")
                return EbookProcessedSectionPayload(
                    documentHTML: Data("<unexpected/>".utf8),
                    segmentSidecar: Data()
                )
            }
        }
        for _ in 0..<1_000 {
            if await deduper.inFlightWaiterCountForTesting(key: sectionAKey) == 1 {
                break
            }
            await Task.yield()
        }
        let coalescedCount = await deduper.inFlightWaiterCountForTesting(key: sectionAKey)
        XCTAssertEqual(coalescedCount, 1)

        // Cancel the coalesced authoritative waiter; only the speculative waiter remains,
        // so section A must revert to speculative and be cancellable by an authoritative section B request.
        authoritativeATask.cancel()
        do {
            _ = try await authoritativeATask.value
            XCTFail("Expected cancelled authoritative waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        for _ in 0..<1_000 {
            if await deduper.inFlightWaiterCountForTesting(key: sectionAKey) == 0 {
                break
            }
            await Task.yield()
        }
        let remainingCoalescedCount = await deduper.inFlightWaiterCountForTesting(key: sectionAKey)
        XCTAssertEqual(remainingCoalescedCount, 0)

        let sectionBResult = try await deduper.process(key: sectionBKey, isSpeculative: false) {
            EbookProcessedSectionPayload(
                documentHTML: Data("<section-b/>".utf8),
                segmentSidecar: Data()
            )
        }
        XCTAssertFalse(sectionBResult.didCoalesce)
        XCTAssertEqual(sectionBResult.payload.documentHTML, Data("<section-b/>".utf8))

        await fulfillment(of: [sectionACancelled], timeout: 2.0)
        do {
            _ = try await speculativeATask.value
            XCTFail("Expected speculative section A to be cancelled once authoritative waiter departed")
        } catch is CancellationError {
            // Expected.
        }
    }

    func testNavigationPreloadIgnoresCommentsAndRejectsIncompleteOrDTDMarkup() {
        let manifest = """
        <package><manifest>
          <!-- <item properties="nav" href="comment.xhtml"/> -->
          <item properties="nav" href="actual.xhtml"/>
        </manifest></package>
        """
        XCTAssertEqual(EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs(manifest).navHref, "actual.xhtml")
        XCTAssertNil(EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs(String(manifest.dropLast(10))).navHref)
        XCTAssertNil(EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs("<!DOCTYPE package>" + manifest).navHref)
    }

    func testParseOPFNavigationDocumentHrefsExtractsNavAndNCX() {
        let epub3OPF = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <manifest>
            <item id="toc" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx"><itemref idref="ch1"/></spine>
        </package>
        """
        let epub3Result = EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs(epub3OPF)
        XCTAssertEqual(epub3Result.navHref, "nav.xhtml")
        XCTAssertEqual(epub3Result.ncxHref, "toc.ncx")

        let epub2OPF = """
        <opf:package xmlns:opf="http://www.idpf.org/2007/opf" version="2.0">
          <opf:manifest>
            <opf:item id="ncx-main" href="OEBPS/toc.ncx" media-type="application/x-dtbncx+xml"/>
          </opf:manifest>
          <opf:spine toc="ncx-main"><opf:itemref idref="ch1"/></opf:spine>
        </opf:package>
        """
        let epub2Result = EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs(epub2OPF)
        XCTAssertNil(epub2Result.navHref)
        XCTAssertEqual(epub2Result.ncxHref, "OEBPS/toc.ncx")

        let entityOPF = """
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <manifest>
            <item id="toc" href="nav/a%20&amp;%20b.xhtml#toc" media-type="application/xhtml+xml" properties="nav"/>
          </manifest>
          <spine/>
        </package>
        """
        let entityResult = EbookURLSchemeHandler.parseOPFNavigationDocumentHrefs(entityOPF)
        XCTAssertEqual(entityResult.navHref, "nav/a%20&%20b.xhtml#toc")
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref(
                entityResult.navHref!,
                relativeTo: "OEBPS/content.opf"
            ),
            "OEBPS/nav/a & b.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref(
                "../nav/%E7%9B%AE%E6%AC%A1.xhtml?v=1#top",
                relativeTo: "OEBPS/sub/content.opf"
            ),
            "OEBPS/nav/目次.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref(
                "/nav.xhtml",
                relativeTo: "OEBPS/content.opf"
            ),
            "nav.xhtml"
        )
        // Percent-encoded slashes and dot segments must not alter path traversal.
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref(
                "%2Fnav.xhtml",
                relativeTo: "OEBPS/content.opf"
            ),
            "OEBPS//nav.xhtml"
        )
        XCTAssertEqual(
            EbookURLSchemeHandler.resolveOPFRelativeHref(
                "%2E%2E/nav.xhtml",
                relativeTo: "OEBPS/sub/content.opf"
            ),
            "OEBPS/sub/../nav.xhtml"
        )
    }

    func testViewerAssetCacheServesPrewarmedAssetsSynchronously() throws {
        let cache = EbookViewerAssetCache()
        XCTAssertNil(cache.cachedViewerHTMLAsset())
        let html = try XCTUnwrap(cache.viewerHTMLAsset())
        XCTAssertEqual(html.mimeType, "text/html")
        XCTAssertEqual(html.textEncodingName, "utf-8")
        XCTAssertFalse(html.data.isEmpty)
        XCTAssertEqual(cache.cachedViewerHTMLAsset()?.data, html.data)

        let moduleURL = try XCTUnwrap(
            URL(string: "ebook://ebook/load/viewer-assets/foliate-js/paginator.js")
        )
        XCTAssertNil(cache.cachedAsset(forWebPath: moduleURL.path))
        let moduleAsset = try XCTUnwrap(cache.asset(forWebURL: moduleURL))
        XCTAssertFalse(moduleAsset.data.isEmpty)
        XCTAssertEqual(cache.cachedAsset(forWebPath: moduleURL.path)?.data, moduleAsset.data)
    }

    func testDecodedEbookProcessedSectionCacheSliceMatchesArray() throws {
        let payload = EbookProcessedSectionPayload(
            documentHTML: Data("<html><body>slice</body></html>".utf8),
            segmentSidecar: Data("{\"v\":1}".utf8)
        )
        let prefix: [UInt8] = [0xAA, 0xBB, 0xCC]
        let encoded = encodedEbookProcessedSectionCacheValue(payload)
        let combined = prefix + encoded
        let slice = combined[prefix.count...]
        let decodedArray = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(encoded))
        let decodedSlice = try XCTUnwrap(decodedEbookProcessedSectionCacheValue(slice))
        XCTAssertEqual(decodedSlice.documentHTML, decodedArray.documentHTML)
        XCTAssertEqual(decodedSlice.segmentSidecar, decodedArray.segmentSidecar)
        XCTAssertEqual(decodedSlice.isAuthoritativelyProcessed, decodedArray.isAuthoritativelyProcessed)
    }

    @MainActor
    func testNativeBootstrapPayloadPopulatesEntriesAndPreloadedTexts() async throws {
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/bootstrap-fixture.epub")!
        let containerXML = """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let opfXML = "<package><spine/></package>"
        let bytes = EBookZIPPathFixture.archive([
            .init(name: Data("mimetype".utf8), bytes: Data("application/epub+zip".utf8)),
            .init(name: Data("META-INF/container.xml".utf8), bytes: Data(containerXML.utf8)),
            .init(name: Data("OPS/book.opf".utf8), bytes: Data(opfXML.utf8)),
            .init(name: Data("OPS/chapter.xhtml".utf8), bytes: Data("<html><body>hi</body></html>".utf8)),
        ])
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: fileURL)
        let pkg = try ReaderEBookServingPackage(
            sourceURL: sourceURL,
            snapshot: snapshot,
            packageDocumentPath: "OPS/book.opf"
        )
        let store = ReaderEBookServingSessionStore()
        let lease = try store.install(pkg)
        let handler = EbookURLSchemeHandler()
        handler.packageSessions = store
        handler.readerFileManager = ReaderFileManager()

        let payload = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: lease.id
        )
        guard let unwrapped = payload else {
            XCTFail("Expected native bootstrap payload")
            return
        }
        XCTAssertEqual(unwrapped["packageDocumentPath"] as? String, "OPS/book.opf")
        guard let entries = unwrapped["entries"] as? [[String: any Sendable]] else {
            XCTFail("Expected entries array")
            return
        }
        XCTAssertEqual(entries.count, 4)
        let preloaded = try XCTUnwrap(unwrapped["preloadedTexts"] as? [String: String])
        XCTAssertEqual(preloaded["META-INF/container.xml"], containerXML)
        XCTAssertEqual(preloaded["OPS/book.opf"], opfXML)
        XCTAssertNil(preloaded["OPS/chapter.xhtml"])
        XCTAssertEqual(pkg.preloadedBootstrapTexts, preloaded)

        let mismatched = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: UUID().uuidString
        )
        XCTAssertNil(mismatched)
    }

    func testPreloadedBootstrapTextsSkipsNonUTF8XML() async throws {
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/non-utf8-bootstrap.epub")!
        let containerXML = """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let invalidUTF8OPF = Data([0xFF, 0xFE, 0x3C, 0x00, 0x70, 0x00])
        let bytes = EBookZIPPathFixture.archive([
            .init(name: Data("mimetype".utf8), bytes: Data("application/epub+zip".utf8)),
            .init(name: Data("META-INF/container.xml".utf8), bytes: Data(containerXML.utf8)),
            .init(name: Data("OPS/book.opf".utf8), bytes: invalidUTF8OPF),
        ])
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: fileURL)
        let pkg = try ReaderEBookServingPackage(
            sourceURL: sourceURL,
            snapshot: snapshot,
            packageDocumentPath: "OPS/book.opf"
        )
        XCTAssertEqual(pkg.preloadedBootstrapTexts["META-INF/container.xml"], containerXML)
        XCTAssertNil(pkg.preloadedBootstrapTexts["OPS/book.opf"])
    }

    func testPreloadedBootstrapTextsStripsUTF8BOM() async throws {
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/utf8-bom-bootstrap.epub")!
        let containerXML = """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let opfXML = "<?xml version=\"1.0\"?><package><spine/></package>"
        let bomOPF = Data([0xEF, 0xBB, 0xBF]) + Data(opfXML.utf8)
        let bytes = EBookZIPPathFixture.archive([
            .init(name: Data("mimetype".utf8), bytes: Data("application/epub+zip".utf8)),
            .init(name: Data("META-INF/container.xml".utf8), bytes: Data(containerXML.utf8)),
            .init(name: Data("OPS/book.opf".utf8), bytes: bomOPF),
        ])
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: fileURL)
        let pkg = try ReaderEBookServingPackage(
            sourceURL: sourceURL,
            snapshot: snapshot,
            packageDocumentPath: "OPS/book.opf"
        )
        XCTAssertEqual(pkg.preloadedBootstrapTexts["OPS/book.opf"], opfXML)
        XCTAssertFalse(pkg.preloadedBootstrapTexts["OPS/book.opf"]?.hasPrefix("\u{FEFF}") ?? true)
    }

    func testExtractLinkedStylesheetHrefsParsesAndFiltersHeadLinks() {
        let html = """
        <?xml version="1.0" encoding="utf-8"?>
        <html>
          <head>
            <link rel="stylesheet" href="css/main.css"/>
            <link href='css/vert.css#frag' rel='stylesheet' type='text/css'/>
            <link rel="alternate stylesheet" href="css/alt.css"/>
            <link rel="stylesheet" href="https://example.com/remote.css"/>
            <link rel="stylesheet" href="data:text/css,body{}"/>
            <link rel="stylesheet" href="//cdn.example.com/a.css"/>
            <link rel="icon" href="favicon.ico"/>
            <link rel="stylesheet" href="css/three.css"/>
            <link rel="stylesheet" href="css/four.css"/>
            <link rel="stylesheet" href="css/five.css"/>
          </head>
          <body>
            <link rel="stylesheet" href="css/after-head.css"/>
          </body>
        </html>
        """
        XCTAssertEqual(
            EbookURLSchemeHandler.extractLinkedStylesheetHrefs(fromSectionHTML: html, maxCount: 4),
            ["css/main.css", "css/vert.css", "css/three.css", "css/four.css"]
        )
    }

    @MainActor
    func testNativeBootstrapDefersDirectionForMissingUnicodeStylesheetAlias() async throws {
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/literal.epub")!
        let opfPath = "OPS/caf\u{e9}.opf"
        let container = """
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
          <rootfile full-path="\(opfPath)" media-type="application/oebps-package+xml"/>
        </rootfiles></container>
        """
        let opf = """
        <package xmlns="http://www.idpf.org/2007/opf"><manifest>
          <item id="ch" href="ch.xhtml" media-type="application/xhtml+xml"/>
          <item id="css" href="caf%C3%A9.css" media-type="text/css"/>
        </manifest><spine><itemref idref="ch"/></spine></package>
        """
        let chapter = """
        <html><head>
          <link rel="stylesheet" href="caf%C3%A9.css"/>
          <link rel="stylesheet" href="cafe%CC%81.css"/>
        </head><body><p>本文</p></body></html>
        """
        let css = "html { writing-mode: vertical-rl; }"
        let cssPath = "OPS/caf\u{e9}.css"
        let files = [("mimetype", "application/epub+zip"), ("META-INF/container.xml", container),
                     (opfPath, opf), ("OPS/ch.xhtml", chapter), (cssPath, css)]
        let bytes = EBookZIPPathFixture.archive(files.map {
            .init(name: Data($0.0.utf8), bytes: Data($0.1.utf8))
        })
        let package = try EBookZIPPathFixture.withFile(bytes) { url in
            let snapshot = try ReaderEBookPackageSnapshot.retainCoordinatedFile(at: url, maximumBytes: 1_000_000)
            return try ReaderEBookServingPackage(sourceURL: sourceURL, snapshot: snapshot)
        }
        XCTAssertEqual(package.preloadedBootstrapText(for: opfPath), opf)
        XCTAssertNil(package.preloadedBootstrapText(for: "OPS/cafe\u{301}.opf"))
        let store = ReaderEBookServingSessionStore()
        let lease = try store.install(package)
        let handler = EbookURLSchemeHandler()
        handler.packageSessions = store
        handler.readerFileManager = ReaderFileManager()
        let result = await handler.nativeBootstrapPayload(loaderURL: sourceURL, packageSessionID: lease.id)
        let payload = try XCTUnwrap(result)
        XCTAssertNil(payload["initialSectionWritingDirections"])
        let preloaded = try XCTUnwrap(payload["preloadedTexts"] as? [String: String])
        XCTAssertEqual(preloaded["OPS/ch.xhtml"], chapter)
        XCTAssertEqual(preloaded[cssPath], css)
        XCTAssertFalse(preloaded.keys.contains { $0.utf8.elementsEqual("OPS/cafe\u{301}.css".utf8) })
    }

    @MainActor
    func testNativeBootstrapPayloadPreloadsInitialSectionAndStylesheets() async throws {
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/preload-section-fixture.epub")!
        let containerXML = """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let opfXML = """
            <?xml version="1.0" encoding="utf-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <manifest>
                <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch3" href="text/ch3.xhtml" media-type="application/xhtml+xml"/>
                <item id="css1" href="styles/main.css" media-type="text/css"/>
                <item id="css2" href="styles/huge.css" media-type="text/css"/>
                <item id="css3" href="styles/limit.css" media-type="text/css"/>
              </manifest>
              <spine>
                <itemref idref="ch1"/>
                <itemref idref="ch2"/>
                <itemref idref="ch3"/>
              </spine>
            </package>
            """
        let chapter = """
            <?xml version="1.0" encoding="utf-8"?>
            <html><head><link rel="stylesheet" href="../styles/main.css"/><link rel="stylesheet" href="../styles/huge.css"/><link rel="stylesheet" href="../styles/limit.css"/></head><body><p>one</p></body></html>
            """
        let ch1HTML = chapter + String(repeating: " ", count: 262_144 - chapter.utf8.count)
        let ch2HTML = """
            <?xml version="1.0" encoding="utf-8"?>
            <html><head><link rel="stylesheet" href="../styles/main.css"/></head><body><p>two</p></body></html>
            """
        let mainCSS = "html { writing-mode: vertical-rl; }"
        let limitCSS = String(repeating: " ", count: 131_072)
        let hugeCSS = limitCSS + " "
        let bytes = EBookZIPPathFixture.archive([
            .init(name: Data("mimetype".utf8), bytes: Data("application/epub+zip".utf8)),
            .init(name: Data("META-INF/container.xml".utf8), bytes: Data(containerXML.utf8)),
            .init(name: Data("OPS/book.opf".utf8), bytes: Data(opfXML.utf8)),
            .init(name: Data("OPS/text/ch1.xhtml".utf8), bytes: Data(ch1HTML.utf8)),
            .init(name: Data("OPS/text/ch2.xhtml".utf8), bytes: Data(ch2HTML.utf8)),
            .init(name: Data("OPS/text/ch3.xhtml".utf8), bytes: Data((ch1HTML + " ").utf8)),
            .init(name: Data("OPS/styles/limit.css".utf8), bytes: Data(limitCSS.utf8)),
            .init(name: Data("OPS/styles/main.css".utf8), bytes: Data(mainCSS.utf8)),
            .init(name: Data("OPS/styles/huge.css".utf8), bytes: Data(hugeCSS.utf8)),
        ])
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: fileURL)
        let pkg = try ReaderEBookServingPackage(
            sourceURL: sourceURL,
            snapshot: snapshot,
            packageDocumentPath: "OPS/book.opf"
        )
        let store = ReaderEBookServingSessionStore()
        let lease = try store.install(pkg)
        let handler = EbookURLSchemeHandler()
        handler.packageSessions = store
        handler.readerFileManager = ReaderFileManager()

        let defaultResult = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: lease.id,
            initialRestore: nil
        )
        let defaultPayload = try XCTUnwrap(defaultResult)
        let defaultPreloaded = try XCTUnwrap(defaultPayload["preloadedTexts"] as? [String: String])
        XCTAssertEqual(defaultPreloaded["OPS/text/ch1.xhtml"], ch1HTML)
        XCTAssertEqual(defaultPreloaded["OPS/styles/main.css"], mainCSS)
        XCTAssertNil(defaultPreloaded["OPS/styles/huge.css"])
        XCTAssertEqual(defaultPreloaded["OPS/styles/limit.css"], limitCSS)
        XCTAssertNil(defaultPreloaded["OPS/text/ch2.xhtml"])

        let restoredResult = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: lease.id,
            initialRestore: ReaderContentEbookInitialRestore(cfi: "epubcfi(/6/4!/4/2)", fractionalCompletion: nil)
        )
        let restoredPayload = try XCTUnwrap(restoredResult)
        let restoredDirections = try XCTUnwrap(restoredPayload["initialSectionWritingDirections"] as? [String: [String: String]])
        XCTAssertEqual(restoredDirections["OPS/text/ch2.xhtml"], [
            "direction": "vertical",
            "writingMode": "vertical-rl",
        ])
        let restoredPreloaded = restoredPayload["preloadedTexts"] as? [String: String] ?? [:]
        XCTAssertNil(restoredPreloaded["OPS/text/ch2.xhtml"])
        XCTAssertNil(restoredPreloaded["OPS/styles/main.css"])
        XCTAssertNil(restoredPreloaded["OPS/text/ch1.xhtml"])

        let oversizedResult = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: lease.id,
            initialRestore: ReaderContentEbookInitialRestore(cfi: "epubcfi(/6/6!/4/2)", fractionalCompletion: nil)
        )
        let oversizedPayload = try XCTUnwrap(oversizedResult)
        let oversizedPreloaded = try XCTUnwrap(oversizedPayload["preloadedTexts"] as? [String: String])
        XCTAssertNil(oversizedPreloaded["OPS/text/ch3.xhtml"])
        XCTAssertNil(oversizedPreloaded["OPS/styles/main.css"])
    }

    func testFastInspectMatchesSwiftSoupOracleWithMTElement() throws {
        let sidecar = try JSONSerialization.data(withJSONObject: [
            "v": ReaderCompactSegmentSidecarSchema.currentVersion,
            "t": [
                "j": [], "n": [], "s": [], "ns": [], "p": [],
                "h": ["h1"], "x": ["天気"], "sid": ["s1"], "pid": ["p1"],
            ] as [String: Any],
            "s": [
                ["!_m1x1", 0, NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), NSNull(), 0, 0, 0],
            ],
        ])
        let fastHTML = """
        <?xml version='1.0' encoding='utf-8'?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>c1</title><meta charset="utf-8"/></head>
        <body><p><m-c pid="p1"><m-s sid="s1" o="true"><m-m id="_m1x1"><m-t>天気</m-t></m-m></m-s></m-c></p></body>
        </html>
        """
        let oracleHTML = fastHTML.replacingOccurrences(of: "<head>", with: "<head><!-- force-swiftsoup -->")
        XCTAssertTrue(fastInspectProcessedDocumentHTMLDidMatchForTesting(Data(fastHTML.utf8)))
        XCTAssertFalse(fastInspectProcessedDocumentHTMLDidMatchForTesting(Data(oracleHTML.utf8)))

        // Exercise the synchronous and overlapping paths at the exact byte boundary.
        for byteCount in [4095, 4096] {
            let padding = String(repeating: " ", count: byteCount - fastHTML.utf8.count)
            let padded = fastHTML.replacingOccurrences(of: "</head>", with: padding + "</head>")
            let forced = padded.replacingOccurrences(of: "<head>", with: "<head><!-- force-swiftsoup -->")
            XCTAssertEqual(padded.utf8.count, byteCount)
            XCTAssertTrue(fastInspectProcessedDocumentHTMLDidMatchForTesting(Data(padded.utf8)))
            for input in [sidecar, Data(sidecar.dropLast())] {
                let results = try [padded, forced].map { html in
                    let doc = try SwiftSoup.parse(html, "", SwiftSoup.Parser.xmlParser())
                    let proof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: doc))
                    return proof.complete(documentHTML: Data(html.utf8), segmentSidecar: input)
                        .isAuthoritativelyProcessed
                }
                XCTAssertEqual(results, [input == sidecar, input == sidecar])
            }
        }

        let fastDoc = try SwiftSoup.parse(fastHTML, "", SwiftSoup.Parser.xmlParser())
        let oracleDoc = try SwiftSoup.parse(oracleHTML, "", SwiftSoup.Parser.xmlParser())
        let fastProof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: fastDoc))
        let oracleProof = try XCTUnwrap(EbookReaderProcessingCompletionProof(sourceDocument: oracleDoc))
        let fastPayload = fastProof.complete(documentHTML: Data(fastHTML.utf8), segmentSidecar: sidecar)
        let oraclePayload = oracleProof.complete(documentHTML: Data(oracleHTML.utf8), segmentSidecar: sidecar)
        XCTAssertTrue(fastPayload.isAuthoritativelyProcessed)
        XCTAssertEqual(fastPayload.isAuthoritativelyProcessed, oraclePayload.isAuthoritativelyProcessed)

        // Reuse the sidecar work only within one invocation. Reopening cached
        // bytes still checks the revision and ownership against the parsed DOM.
        let marked = oraclePayload.documentHTML
        XCTAssertNotNil(revalidatedReaderProcessingPayload(documentHTML: marked, segmentSidecar: sidecar))
        var changedRevision = sidecar
        changedRevision.append(0x20) // Valid JSON with the same identity projection.
        XCTAssertNil(revalidatedReaderProcessingPayload(documentHTML: marked, segmentSidecar: changedRevision))
        let changedSurface = String(decoding: marked, as: UTF8.self)
            .replacingOccurrences(of: "天気", with: "雨天")
        XCTAssertNil(revalidatedReaderProcessingPayload(
            documentHTML: Data(changedSurface.utf8), segmentSidecar: sidecar
        ))
        XCTAssertFalse(oracleProof.complete(
            documentHTML: Data(oracleHTML.utf8), segmentSidecar: sidecar
        ).isAuthoritativelyProcessed)

        let fastMarkerDoc = try SwiftSoup.parse(String(decoding: fastPayload.documentHTML, as: UTF8.self), "", SwiftSoup.Parser.xmlParser())
        let oracleMarkerDoc = try SwiftSoup.parse(String(decoding: oraclePayload.documentHTML, as: UTF8.self), "", SwiftSoup.Parser.xmlParser())
        let markerSelector = "meta[name=mnb-pretransformed-ebook-sidecar]"
        let fastDigest = try fastMarkerDoc.select(markerSelector).attr("data-mnb-reader-coverage-digest")
        let oracleDigest = try oracleMarkerDoc.select(markerSelector).attr("data-mnb-reader-coverage-digest")
        XCTAssertFalse(fastDigest.isEmpty)
        XCTAssertEqual(fastDigest, oracleDigest)
    }

    func testViewerAssetResolutionRejectsTraversalAndForeignOriginsWhileAcceptingValidAssets() throws {
        let rejectedURLStrings = [
            "ebook://ebook/load/viewer-assets/..%2FInfo.plist",
            "ebook://ebook/load/viewer-assets/..%2F..%2FInfo.plist",
            "ebook://ebook/load/viewer-assets/foliate-js/..%2F..%2FInfo.plist",
            "ebook://ebook/load/viewer-assets/foliate-js/%2e%2e/Info.plist",
            "ebook://ebook/load/viewer-assets/foliate-js/../Info.plist",
            "ebook://ebook/load/viewer-assets/foliate-js/./paginator.js",
            "ebook://ebook/load/viewer-assets/foliate-js//paginator.js",
            "ebook://ebook/load/viewer-assets/foliate-js/a%5Cb.js",
            "ebook://ebook/load/viewer-assets/Info.plist",
            "ebook://ebook/load/viewer-assets/foo.js",
            "ebook://evil/load/viewer-assets/foliate-js/ebook-viewer.bundle.js",
            "https://ebook/load/viewer-assets/foliate-js/ebook-viewer.bundle.js",
            "ebook://ebook:8080/load/viewer-assets/foliate-js/ebook-viewer.bundle.js",
        ]
        for urlString in rejectedURLStrings {
            let url = try XCTUnwrap(URL(string: urlString), "Expected test URL to parse: \(urlString)")
            XCTAssertNil(
                EbookURLSchemeHandler.bundleURLFromWebURL(url),
                "Expected bundleURLFromWebURL to reject \(urlString)"
            )
            XCTAssertNil(
                EbookViewerAssetCache.validatedRelativeAssetPath(from: url),
                "Expected validatedRelativeAssetPath to reject \(urlString)"
            )
        }

        let validURLStrings = [
            "ebook://ebook/load/viewer-assets/foliate-js/ebook-viewer.bundle.js",
            "ebook://ebook/load/viewer-assets/foliate-js/paginator.js",
            "ebook://ebook/load/viewer-assets/foliate-js/book-endcap.css",
            "ebook://ebook/load/viewer-assets/foliate-js/ui/menu.js",
        ]
        let cache = EbookViewerAssetCache()
        for urlString in validURLStrings {
            let url = try XCTUnwrap(URL(string: urlString))
            let resolved = try XCTUnwrap(
                EbookURLSchemeHandler.bundleURLFromWebURL(url),
                "Expected bundleURLFromWebURL to accept \(urlString)"
            )
            XCTAssertTrue(
                resolved.path.contains("/foliate-js/"),
                "Expected resolved asset inside foliate-js: \(resolved.path)"
            )
            let loaded = try XCTUnwrap(cache.asset(forWebURL: url))
            XCTAssertFalse(loaded.data.isEmpty)
            XCTAssertEqual(cache.cachedAsset(forWebURL: url)?.data, loaded.data)
        }

        // Foreign origins and traversal URLs must not hit already-cached entries.
        let evilBundleURL = try XCTUnwrap(
            URL(string: "ebook://evil/load/viewer-assets/foliate-js/ebook-viewer.bundle.js")
        )
        XCTAssertNil(cache.cachedAsset(forWebURL: evilBundleURL))
        XCTAssertNil(try cache.asset(forWebURL: evilBundleURL))
        XCTAssertNil(cache.cachedAsset(forWebPath: "/load/viewer-assets/foliate-js/../Info.plist"))
    }

    func testExtractLinkedStylesheetHrefsStripsSelfClosingSlashOnUnquotedHref() {
        let html = #"<head><link rel=stylesheet href=styles/main.css/><link rel="stylesheet" href="styles/book.css" /><link rel="alternate stylesheet" href="styles/alt.css"/><link rel="stylesheet" href="https://example.com/remote.css"/></head>"#
        XCTAssertEqual(
            EbookURLSchemeHandler.extractLinkedStylesheetHrefs(fromSectionHTML: html),
            ["styles/main.css", "styles/book.css"]
        )
    }

    func testWritingDirectionIncludesLateHeadStylesheetsAndDefersForUnscannedBodyStyles() {
        let html = "<html><head>" + String(repeating: " ", count: 35_000)
            + #"<link rel="stylesheet" href="late.css"></head><body class="chapter">本文</body></html>"#
        let hrefs = EbookURLSchemeHandler.extractLinkedStylesheetHrefs(fromSectionHTML: html)
        XCTAssertEqual(hrefs, ["late.css"])
        let direction = EbookURLSchemeHandler.detectInitialSectionWritingDirection(
            html: html, subpath: "OPS/ch1.xhtml", cssHrefs: hrefs,
            loadCSS: { $0 == "OPS/late.css" ? ".chapter { writing-mode: vertical-rl }" : nil }
        )
        XCTAssertEqual(direction?.writingMode, "vertical-rl")

        for tag in [#"<LINK rel="stylesheet" href="late.css">"#, "<style>body{writing-mode:vertical-rl}</style>"] {
            let start = #"<html><head></head><body class="chapter">"#
            for offset in [65_518, 65_534, 65_550] {
                let section = start + String(repeating: " ", count: offset - start.utf8.count) + tag + "</body></html>"
                XCTAssertNil(EbookURLSchemeHandler.detectInitialSectionWritingDirection(
                    html: section, subpath: "OPS/ch1.xhtml", cssHrefs: [], loadCSS: { _ in nil }
                ))
            }
        }
    }

    @MainActor
    func testDetectInitialSectionWritingDirectionHandlesCommentsExternalLinksAndTruncation() async throws {
        // Commented-out <html class="hltr"> and <link rel="stylesheet"> must be ignored.
        let commentedHTML = """
        <!-- <html class="hltr"> --><html class="vrtl"><head><!-- <link rel="stylesheet" href="ignored.css"/> --></head><body><p>本文</p></body></html>
        """
        XCTAssertEqual(
            EbookURLSchemeHandler.extractLinkedStylesheetHrefs(fromSectionHTML: commentedHTML),
            []
        )
        let commentedDirection = EbookURLSchemeHandler.detectInitialSectionWritingDirection(
            html: commentedHTML,
            subpath: "OPS/ch1.xhtml",
            cssHrefs: [],
            loadCSS: { _ in nil }
        )
        XCTAssertEqual(commentedDirection?.direction, "vertical")
        XCTAssertEqual(commentedDirection?.writingMode, "vertical-rl")

        // External stylesheet link and stylesheet link inside <body> must defer to JS.
        let externalLinkHTML = #"<html><head><link rel="stylesheet" href="https://example.com/style.css"/></head><body class="p-text"><p>hi</p></body></html>"#
        XCTAssertNil(
            EbookURLSchemeHandler.detectInitialSectionWritingDirection(
                html: externalLinkHTML,
                subpath: "OPS/ch1.xhtml",
                cssHrefs: [],
                loadCSS: { _ in nil }
            )
        )
        let bodyLinkHTML = #"<html><head></head><body class="p-text"><link rel="stylesheet" href="body.css"/><p>hi</p></body></html>"#
        XCTAssertNil(
            EbookURLSchemeHandler.detectInitialSectionWritingDirection(
                html: bodyLinkHTML,
                subpath: "OPS/ch1.xhtml",
                cssHrefs: [],
                loadCSS: { _ in nil }
            )
        )

        // hrtl resolves horizontal; bare body.vertical without vertical CSS does not resolve vertical.
        let hrtlHTML = #"<html class="hrtl"><head></head><body><p>hi</p></body></html>"#
        let hrtlDirection = EbookURLSchemeHandler.detectInitialSectionWritingDirection(
            html: hrtlHTML,
            subpath: "OPS/ch1.xhtml",
            cssHrefs: [],
            loadCSS: { _ in nil }
        )
        XCTAssertEqual(hrtlDirection?.direction, "horizontal")
        XCTAssertEqual(hrtlDirection?.writingMode, "horizontal-tb")

        let bareVerticalClassHTML = #"<html><head><link rel="stylesheet" href="vert.css"/></head><body class="vertical"><p>hi</p></body></html>"#
        let bareVerticalDirection = EbookURLSchemeHandler.detectInitialSectionWritingDirection(
            html: bareVerticalClassHTML,
            subpath: "OPS/ch1.xhtml",
            cssHrefs: ["vert.css"],
            loadCSS: { _ in "p { color: black; }" }
        )
        XCTAssertEqual(bareVerticalDirection?.direction, "horizontal")
        XCTAssertEqual(bareVerticalDirection?.writingMode, "horizontal-tb")

        let unstyledBodyHTML = #"<html><head><link rel="stylesheet" href="plain.css"/></head><body><p>hi</p></body></html>"#
        XCTAssertNil(
            EbookURLSchemeHandler.detectInitialSectionWritingDirection(
                html: unstyledBodyHTML,
                subpath: "OPS/ch1.xhtml",
                cssHrefs: ["plain.css"],
                loadCSS: { _ in "p { color: black; }" }
            )
        )

        // 5 linked stylesheets where #5 sets vertical-rl must fall back to JS rather than misclassifying horizontal.
        let sourceURL = URL(string: "ebook://ebook/load/local/Books/five-stylesheets-fixture.epub")!
        let containerXML = """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let opfXML = """
            <?xml version="1.0" encoding="utf-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <manifest>
                <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c1" href="styles/c1.css" media-type="text/css"/>
                <item id="c2" href="styles/c2.css" media-type="text/css"/>
                <item id="c3" href="styles/c3.css" media-type="text/css"/>
                <item id="c4" href="styles/c4.css" media-type="text/css"/>
                <item id="c5" href="styles/c5.css" media-type="text/css"/>
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """
        let ch1HTML = """
            <?xml version="1.0" encoding="utf-8"?>
            <html><head>
              <link rel="stylesheet" href="../styles/c1.css"/>
              <link rel="stylesheet" href="../styles/c2.css"/>
              <link rel="stylesheet" href="../styles/c3.css"/>
              <link rel="stylesheet" href="../styles/c4.css"/>
              <link rel="stylesheet" href="../styles/c5.css"/>
            </head><body class="p-text"><p>縦書き</p></body></html>
            """
        let bytes = EBookZIPPathFixture.archive([
            .init(name: Data("mimetype".utf8), bytes: Data("application/epub+zip".utf8)),
            .init(name: Data("META-INF/container.xml".utf8), bytes: Data(containerXML.utf8)),
            .init(name: Data("OPS/book.opf".utf8), bytes: Data(opfXML.utf8)),
            .init(name: Data("OPS/text/ch1.xhtml".utf8), bytes: Data(ch1HTML.utf8)),
            .init(name: Data("OPS/styles/c1.css".utf8), bytes: Data("p { margin: 0; }".utf8)),
            .init(name: Data("OPS/styles/c2.css".utf8), bytes: Data("p { padding: 0; }".utf8)),
            .init(name: Data("OPS/styles/c3.css".utf8), bytes: Data("p { color: #000; }".utf8)),
            .init(name: Data("OPS/styles/c4.css".utf8), bytes: Data("p { text-indent: 1em; }".utf8)),
            .init(name: Data("OPS/styles/c5.css".utf8), bytes: Data("body { writing-mode: vertical-rl; }".utf8)),
        ])
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: fileURL)
        let pkg = try ReaderEBookServingPackage(
            sourceURL: sourceURL,
            snapshot: snapshot,
            packageDocumentPath: "OPS/book.opf"
        )
        let store = ReaderEBookServingSessionStore()
        let lease = try store.install(pkg)
        let handler = EbookURLSchemeHandler()
        handler.packageSessions = store
        handler.readerFileManager = ReaderFileManager()

        let result = await handler.nativeBootstrapPayload(
            loaderURL: sourceURL,
            packageSessionID: lease.id,
            initialRestore: nil
        )
        let payload = try XCTUnwrap(result)
        XCTAssertNil(payload["initialSectionWritingDirections"])
        let preloaded = try XCTUnwrap(payload["preloadedTexts"] as? [String: String])
        XCTAssertEqual(preloaded["OPS/text/ch1.xhtml"], ch1HTML)
        XCTAssertNotNil(preloaded["OPS/styles/c1.css"])
    }

    @MainActor
    func testDiscardUnclaimedStartupBootstrapClearsStateAndClosesWindow() {
        let bootstrap = ReaderStartupEBookWebViewBootstrap.makeForTesting()
        let targetURL = URL(string: "ebook://ebook/load/local/Books/discard.epub")!
        bootstrap.prepareIfNeeded(
            targetURL: targetURL,
            userScripts: [],
            sharedReaderFontAsset: nil
        )
        XCTAssertTrue(bootstrap.hasUnclaimedBootstrap)
        bootstrap.discardUnclaimedIfNeeded()
        XCTAssertFalse(bootstrap.hasUnclaimedBootstrap)
        XCTAssertNil(bootstrap.claimIfAvailable())

        // Window is closed after discard, so subsequent prepareIfNeeded is a no-op.
        bootstrap.prepareIfNeeded(
            targetURL: targetURL,
            userScripts: [],
            sharedReaderFontAsset: nil
        )
        XCTAssertFalse(bootstrap.hasUnclaimedBootstrap)
    }

    func testViewerHTMLAssetPrefersMinifiedBundle() throws {
        let path = try XCTUnwrap(EbookViewerAssetCache.viewerHTMLPath())
        XCTAssertTrue(path.hasSuffix("/ebook-viewer.bundle.html"), "Unexpected viewer HTML path: \(path)")
        let asset = try XCTUnwrap(EbookViewerAssetCache.shared.viewerHTMLAsset())
        XCTAssertEqual(asset.mimeType, "text/html")
        XCTAssertEqual(asset.textEncodingName, "utf-8")
        let html = try XCTUnwrap(String(data: asset.data, encoding: .utf8))
        let token = EbookURLSchemeHandler.viewerAssetSessionToken
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(html.contains(#"href="/load/viewer-assets/foliate-js/ebook-viewer.bundle.js?v=\#(token)""#))
        XCTAssertTrue(html.contains(#"src="/load/viewer-assets/foliate-js/ebook-viewer.bundle.js?v=\#(token)""#))
        XCTAssertFalse(html.contains(#""/load/viewer-assets/foliate-js/ebook-viewer.bundle.js""#))
    }

    private func chapterWithReaderCSS(head: String) -> String {
        let html = "<html><head>\(head)<style>p{color:black}</style></head><body><p>本文</p></body></html>"
        let response = ebookHTMLDataWithInjectedResponseMetadata(
            Data(html.utf8), baseURL: "ebook://ebook/chapter.xhtml", writingHint: nil, bodyAttributes: [:],
            readerStylesheet: Data("p{color:rgb(10, 20, 30)}".utf8)
        )
        return String(decoding: response, as: UTF8.self)
    }

    @MainActor
    func testInlineOnlyStylePolicyAppliesReaderCSSInWebKit() async throws {
        final class NavigationWaiter: NSObject, WKNavigationDelegate {
            let finished = XCTestExpectation(description: "Chapter loaded")
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                finished.fulfill()
            }
        }

        let policy = #"<meta http-equiv="Content-Security-Policy" content="style-src 'unsafe-inline'">"#
        let html = chapterWithReaderCSS(head: policy)
        XCTAssertTrue(html.contains(policy))
        let webView = WKWebView(frame: .zero)
        let waiter = NavigationWaiter()
        webView.navigationDelegate = waiter
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        XCTAssertNotNil(webView.loadHTMLString(html, baseURL: URL(string: "https://fixture.invalid/")))
        await fulfillment(of: [waiter.finished], timeout: 10)
        let color = try await webView.evaluateJavaScript("getComputedStyle(document.querySelector('p')).color")
        XCTAssertEqual(color as? String, "rgb(10, 20, 30)")
    }

    func testReaderStylesheetRespectsEffectiveStyleDirectiveAndIgnoresFakeMetaTags() {
        func meta(_ content: String) -> String {
            #"<META content="\#(content)" HTTP-EQUIV="CONTENT-SECURITY-POLICY"/>"#
        }
        let inline = meta("default-src 'unsafe-inline'")
        for head in [
            inline, meta("style-src 'self'; style-src-elem 'unsafe-inline' https:"),
            meta("style-src 'unsafe-inline' ebook://ebook/entry-source/")
        ] {
            XCTAssertTrue(chapterWithReaderCSS(head: head).contains(#"<style id="mnb-readability-styles">"#), head)
        }
        for head in [
            "", "<!-- \(inline) -->", "<script>const fake = '\(inline)'</script>",
            meta("style-src 'self' 'unsafe-inline'"), meta("style-src ebook: 'unsafe-inline'"),
            meta("default-src 'unsafe-inline'; style-src 'self'"),
            meta("style-src 'unsafe-inline'; style-src-elem 'none'"),
            meta("style-src 'unsafe-inline' 'nonce-YWJj'")
        ] {
            XCTAssertTrue(chapterWithReaderCSS(head: head).contains(#"<link id="mnb-readability-styles""#), head)
        }
    }

    func testTrailingHeadMarkupPlacesReaderStylesheetAfterPublisherStylesheets() throws {
        let css = Data("p{color:blue}".utf8)
        let input = Data(#"<!DOCTYPE html><html><head><link rel="stylesheet" href="pub.css"><style>p{color:black}</style></head><body><p>本文</p></body></html>"#.utf8)
        let injected = ebookHTMLDataWithInjectedResponseMetadata(
            input,
            baseURL: "ebook://ebook/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            readerStylesheet: css
        )
        let html = try XCTUnwrap(String(data: injected, encoding: .utf8))
        let pubIndex = try XCTUnwrap(html.range(of: #"href="pub.css""#)?.lowerBound)
        let styleIndex = try XCTUnwrap(html.range(of: "<style>p{color:black}</style>")?.lowerBound)
        let readerLinkIndex = try XCTUnwrap(html.range(of: #"id="mnb-readability-styles""#)?.lowerBound)
        let closeHeadIndex = try XCTUnwrap(html.range(of: "</head>")?.lowerBound)
        XCTAssertLessThan(pubIndex, readerLinkIndex)
        XCTAssertLessThan(styleIndex, readerLinkIndex)
        XCTAssertLessThan(readerLinkIndex, closeHeadIndex)

        let noHead = Data("<p>本文</p>".utf8)
        let wrapped = try XCTUnwrap(String(data: ebookHTMLDataWithInjectedResponseMetadata(
            noHead,
            baseURL: "ebook://ebook/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            readerStylesheet: css
        ), encoding: .utf8))
        XCTAssertTrue(wrapped.contains(#"<link id="mnb-readability-styles" rel="stylesheet" href="/load/viewer-assets/reader-styles.css?v=\#(EbookViewerAssetCache.sessionAssetToken)"></head>"#))

        let strayHeadClose = Data(#"<head><link rel="stylesheet" href="pub.css"><body></head><p>本文</p></body>"#.utf8)
        let strayInjected = try XCTUnwrap(String(data: ebookHTMLDataWithInjectedResponseMetadata(
            strayHeadClose,
            baseURL: "ebook://ebook/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            readerStylesheet: css
        ), encoding: .utf8))
        let strayLinkIndex = try XCTUnwrap(strayInjected.range(of: #"id="mnb-readability-styles""#)?.lowerBound)
        let strayBodyIndex = try XCTUnwrap(strayInjected.range(of: "<body")?.lowerBound)
        XCTAssertLessThan(strayLinkIndex, strayBodyIndex)
    }

    func testRegisteredReaderStylesheetAssetServesValidCSS() throws {
        let previous = EbookViewerAssetCache.shared.readerStylesheetAsset()
        defer { EbookViewerAssetCache.shared.setReaderStylesheetAsset(previous) }
        let css = Data("body{color:inherit}".utf8)
        EbookURLSchemeHandler.registerSharedReaderStylesheetData(css)
        let asset = try XCTUnwrap(EbookViewerAssetCache.shared.readerStylesheetAsset())
        XCTAssertEqual(asset.mimeType, "text/css")
        XCTAssertEqual(asset.textEncodingName, "utf-8")
        XCTAssertEqual(asset.data, css)

        let validURL = URL(string: "ebook://ebook/load/viewer-assets/reader-styles.css")!
        XCTAssertEqual(EbookViewerAssetCache.shared.cachedAsset(forWebURL: validURL)?.data, css)
        XCTAssertEqual(try EbookViewerAssetCache.shared.asset(forWebURL: validURL)?.data, css)
        let revisionedCSSURL = URL(string: "ebook://ebook/load/viewer-assets/reader-styles.css?v=\(EbookURLSchemeHandler.viewerAssetSessionToken)")!
        XCTAssertEqual(
            ebookViewerAssetCacheHeaderFields(for: revisionedCSSURL)["Cache-Control"],
            "private, max-age=31536000, immutable"
        )

        for invalidString in [
            "ebook://evil/load/viewer-assets/reader-styles.css",
            "ebook://ebook:8080/load/viewer-assets/reader-styles.css",
            "ebook://user@ebook/load/viewer-assets/reader-styles.css",
        ] {
            let invalidURL = URL(string: invalidString)!
            XCTAssertNil(EbookViewerAssetCache.shared.cachedAsset(forWebURL: invalidURL), invalidString)
            XCTAssertNil(try EbookViewerAssetCache.shared.asset(forWebURL: invalidURL), invalidString)
        }
    }

    func testRegisteredVendorViewerAssetServesJSAndRejectsTraversal() throws {
        let path = EbookURLSchemeHandler.vendorTippyWebPath
        let previous = EbookViewerAssetCache.shared.externalViewerAsset(forWebPath: path)
        defer { EbookViewerAssetCache.shared.setExternalViewerAsset(previous, forWebPath: path) }
        let js = Data("window.__vendorTippyTest = 1;".utf8)
        EbookURLSchemeHandler.registerSharedViewerAssetData(
            js,
            forWebPath: path,
            mimeType: "application/javascript"
        )
        let validURL = URL(string: "ebook://ebook\(path)")!
        let served = try XCTUnwrap(EbookViewerAssetCache.shared.asset(forWebURL: validURL))
        XCTAssertEqual(served.mimeType, "application/javascript")
        XCTAssertEqual(served.textEncodingName, "utf-8")
        XCTAssertEqual(served.data, js)

        let token = EbookURLSchemeHandler.viewerAssetSessionToken
        let revisionedURL = URL(string: "ebook://ebook\(path)?v=\(token)")!
        let servedRevisioned = try XCTUnwrap(EbookViewerAssetCache.shared.cachedAsset(forWebURL: revisionedURL))
        XCTAssertEqual(servedRevisioned.data, js)
        XCTAssertEqual(
            ebookViewerAssetCacheHeaderFields(for: revisionedURL)["Cache-Control"],
            "private, max-age=31536000, immutable"
        )
        for uncachedURL in [
            validURL,
            URL(string: "ebook://ebook\(path)?v=wrong-token")!,
            URL(string: "ebook://evil\(path)?v=\(token)")!,
        ] {
            XCTAssertEqual(
                ebookViewerAssetCacheHeaderFields(for: uncachedURL)["Cache-Control"],
                "no-store, no-cache, must-revalidate",
                uncachedURL.absoluteString
            )
        }

        // Path traversal and wrong-origin URLs are rejected.
        for bad in [
            "/load/viewer-assets/../secret.js",
            "/load/viewer-assets/vendor-tippy.bundle.js?v=1",
        ] {
            EbookURLSchemeHandler.registerSharedViewerAssetData(
                js,
                forWebPath: bad,
                mimeType: "application/javascript"
            )
            XCTAssertNil(EbookViewerAssetCache.shared.externalViewerAsset(forWebPath: bad), bad)
        }
        let evilURL = URL(string: "ebook://evil\(path)")!
        XCTAssertNil(EbookViewerAssetCache.shared.cachedAsset(forWebURL: evilURL))
        XCTAssertNil(try EbookViewerAssetCache.shared.asset(forWebURL: evilURL))
    }

    func testRepeatedRegistrationDoesNotInvalidateAnInFlightViewerAsset() {
        let cache = EbookViewerAssetCache()
        let path = EbookURLSchemeHandler.readerEbookScriptWebPath
        let mime = "application/javascript"
        let original = Data("original".utf8)
        cache.registerExternalViewerAssetProvider(webPath: path, mimeType: mime) {
            cache.registerExternalViewerAssetProvider(webPath: path, mimeType: mime) {
                Data("duplicate".utf8)
            }
            return original
        }
        XCTAssertEqual(cache.externalViewerAsset(forWebPath: path)?.data, original)
        XCTAssertEqual(cache.externalViewerAsset(forWebPath: path)?.data, original)
    }

    func testRetiredViewerAssetProviderCannotPublishOverReplacementOrClear() {
        let cache = EbookViewerAssetCache()
        let path = EbookURLSchemeHandler.readerEbookReadAloudScriptWebPath
        let mime = "application/javascript"
        let current = Data("current".utf8)
        cache.registerExternalViewerAssetProvider(webPath: path, mimeType: mime) {
            cache.setExternalViewerAsset(nil, forWebPath: path)
            cache.registerExternalViewerAssetProvider(webPath: path, mimeType: mime) { current }
            return Data("stale".utf8)
        }
        XCTAssertNil(cache.externalViewerAsset(forWebPath: path))
        XCTAssertEqual(cache.externalViewerAsset(forWebPath: path)?.data, current)

        cache.setExternalViewerAsset(nil, forWebPath: path)
        cache.registerExternalViewerAssetProvider(webPath: path, mimeType: mime) {
            cache.setExternalViewerAsset(nil, forWebPath: path)
            return Data("retired".utf8)
        }
        XCTAssertNil(cache.externalViewerAsset(forWebPath: path))
        XCTAssertNil(cache.externalViewerAsset(forWebPath: path))
    }

    func testLazyExternalViewerAssetProviderLoadsOnceAndSupportsClear() throws {
        let path = EbookURLSchemeHandler.readerEbookReadAloudScriptWebPath
        let previous = EbookViewerAssetCache.shared.externalViewerAsset(forWebPath: path)
        defer { EbookViewerAssetCache.shared.setExternalViewerAsset(previous, forWebPath: path) }
        EbookViewerAssetCache.shared.setExternalViewerAsset(nil, forWebPath: path)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
            var current: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let loads = Counter()
        let js = Data("window.__readAloudProviderTest = 1;".utf8)
        EbookURLSchemeHandler.registerSharedViewerAssetProvider(
            forWebPath: path,
            mimeType: "application/javascript"
        ) {
            _ = loads.increment()
            return js
        }
        XCTAssertEqual(loads.current, 0, "Registering a lazy provider must perform zero I/O")

        // A second provider registration must not replace an already-loaded entry once materialized.
        let token = EbookURLSchemeHandler.viewerAssetSessionToken
        let revisionedURL = URL(string: "ebook://ebook\(path)?v=\(token)")!
        XCTAssertNil(EbookViewerAssetCache.shared.cachedAsset(forWebURL: revisionedURL))
        XCTAssertEqual(loads.current, 0, "cachedAsset(forWebURL:) must stay lock-only and not invoke a lazy provider")

        let first = try XCTUnwrap(EbookViewerAssetCache.shared.asset(forWebURL: revisionedURL))
        XCTAssertEqual(first.data, js)
        XCTAssertEqual(first.mimeType, "application/javascript")
        XCTAssertEqual(loads.current, 1)
        XCTAssertEqual(
            ebookViewerAssetCacheHeaderFields(for: revisionedURL)["Cache-Control"],
            "private, max-age=31536000, immutable"
        )

        let cachedAfterLoad = try XCTUnwrap(EbookViewerAssetCache.shared.cachedAsset(forWebURL: revisionedURL))
        XCTAssertEqual(cachedAfterLoad.data, js)
        XCTAssertEqual(cachedAfterLoad.mimeType, "application/javascript")
        XCTAssertEqual(loads.current, 1)

        EbookURLSchemeHandler.registerSharedViewerAssetProvider(
            forWebPath: path,
            mimeType: "application/javascript"
        ) {
            _ = loads.increment()
            return Data("window.__shouldNotReplace = 1;".utf8)
        }
        let second = try XCTUnwrap(EbookViewerAssetCache.shared.asset(forWebURL: revisionedURL))
        XCTAssertEqual(second.data, js)
        XCTAssertEqual(loads.current, 1)

        EbookViewerAssetCache.shared.setExternalViewerAsset(nil, forWebPath: path)
        XCTAssertNil(EbookViewerAssetCache.shared.cachedAsset(forWebURL: revisionedURL))
    }

    func testInjectedReaderScriptsUseRevisionedHeadTagsAndRespectScriptCSP() throws {
        let token = EbookURLSchemeHandler.viewerAssetSessionToken
        let readerJS = Data("window.__readerScript = 1;".utf8)
        let verticalJS = Data("window.__verticalScript = 2;".utf8)
        let mediaBootstrap = ebookProcessedSectionMediaBootstrapMarkup()
        let input = Data(#"<!DOCTYPE html><html><head><title>Ch</title></head><body><p>本文</p></body></html>"#.utf8)
        let injected = ebookHTMLDataWithInjectedResponseMetadata(
            input,
            baseURL: "ebook://ebook/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            additionalHeadMarkup: mediaBootstrap,
            readerEbookScript: readerJS,
            readerVerticalWritingScript: verticalJS
        )
        let html = try XCTUnwrap(String(data: injected, encoding: .utf8))
        let readerTag = #"<script defer id="mnb-ebook-reader-script" src="ebook://ebook/load/viewer-assets/reader-ebook.bundle.js?v=\#(token)"></script>"#
        let verticalTag = #"<script defer id="mnb-ebook-vertical-writing-script" src="ebook://ebook/load/viewer-assets/reader-vertical-writing.bundle.js?v=\#(token)"></script>"#
        let readerIdx = try XCTUnwrap(html.range(of: readerTag)?.lowerBound)
        let verticalIdx = try XCTUnwrap(html.range(of: verticalTag)?.lowerBound)
        let mediaIdx = try XCTUnwrap(html.range(of: "ebook-package-media.js?v=\(token)")?.lowerBound)
        XCTAssertLessThan(mediaIdx, readerIdx)
        XCTAssertLessThan(readerIdx, verticalIdx)

        let cspInput = Data(#"<!DOCTYPE html><html><head><meta http-equiv="Content-Security-Policy" content="script-src 'unsafe-inline'"></head><body><p>本文</p></body></html>"#.utf8)
        let cspReaderJS = Data("window.__x='</SCRIPT><!--';".utf8)
        let cspVerticalJS = Data("window.__verticalScript = 2; window.__marker='<!--</SCRIPT>'; // trailing comment".utf8)
        let cspInjected = ebookHTMLDataWithInjectedResponseMetadata(
            cspInput,
            baseURL: "ebook://ebook/chapter.xhtml",
            writingHint: nil,
            bodyAttributes: [:],
            readerEbookScript: cspReaderJS,
            readerVerticalWritingScript: cspVerticalJS
        )
        let cspHTML = try XCTUnwrap(String(data: cspInjected, encoding: .utf8))
        let readerOpen = #"<script id="mnb-ebook-reader-script">"#
        let verticalOpen = #"<script id="mnb-ebook-vertical-writing-script">"#
        let scriptClose = "</script>"
        XCTAssertTrue(cspHTML.contains(#"<script id="mnb-ebook-reader-script">window.__x='<\/script><\!--';</script>"#))
        XCTAssertTrue(cspHTML.contains(verticalOpen))
        XCTAssertTrue(cspHTML.contains("// trailing comment\n};"))
        XCTAssertTrue(cspHTML.contains("DOMContentLoaded"))

        func inlineScriptBody(openingTag: String) throws -> String {
            let start = try XCTUnwrap(cspHTML.range(of: openingTag)?.upperBound)
            let end = try XCTUnwrap(cspHTML.range(of: scriptClose, range: start..<cspHTML.endIndex)?.lowerBound)
            return String(cspHTML[start..<end])
        }

        let jsContext = try XCTUnwrap(JSContext())
        jsContext.evaluateScript("var window = this; var document = { readyState: 'complete', addEventListener: function() {} };")
        jsContext.evaluateScript(try inlineScriptBody(openingTag: readerOpen))
        XCTAssertNil(jsContext.exception)
        XCTAssertEqual(jsContext.evaluateScript("window.__x")?.toString(), "</script><!--")

        jsContext.evaluateScript(try inlineScriptBody(openingTag: verticalOpen))
        XCTAssertNil(jsContext.exception)
        XCTAssertEqual(jsContext.evaluateScript("window.__verticalScript")?.toInt32(), 2)
        XCTAssertEqual(jsContext.evaluateScript("window.__marker")?.toString(), "<!--</script>")
    }

    func testReadabilityScriptsExcludeEbookScheme() {
        let ebookURL = URL(string: "ebook://ebook/load/book.epub")!
        let webURL = URL(string: "https://example.com/article")!
        XCTAssertFalse(Readability.shared.userScript.applies(to: ebookURL))
        XCTAssertTrue(Readability.shared.userScript.applies(to: webURL))
        XCTAssertFalse(ReadabilityImagesUserScript.shared.userScript.applies(to: ebookURL))
        XCTAssertTrue(ReadabilityImagesUserScript.shared.userScript.applies(to: webURL))
    }
}
