import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LakeOfFireOPDS

final class Wave6OPDSRegressionTests: XCTestCase {
    private let baseURL = URL(string: "https://catalog.example/opds/feed.atom")!

    func testOPDS1RejectsInternalDTDEntityDeclarations() {
        let xml = """
        <!DOCTYPE feed [
          <!ENTITY a "AAAAAAAAAA">
          <!ENTITY b "&a;&a;&a;&a;&a;">
        ]>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Catalog &b;</title>
        </feed>
        """
        let response = URLResponse(
            url: baseURL,
            mimeType: "application/atom+xml",
            expectedContentLength: -1,
            textEncodingName: "utf-8"
        )
        XCTAssertThrowsError(try OPDS1Parser.parse(xmlData: Data(xml.utf8), url: baseURL, response: response)) { error in
            guard case OPDS1ParserError.rootNotFound = error else {
                return XCTFail("Expected OPDS1ParserError.rootNotFound, got \(error)")
            }
        }
    }

    func testOpenSearchRejectsInternalDTDEntityDeclarations() {
        let xml = """
        <!DOCTYPE OpenSearchDescription [
          <!ENTITY a "x">
          <!ENTITY b "&a;&a;">
        ]>
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url type="application/atom+xml" template="https://example.com/search?q={searchTerms}"/>
        </OpenSearchDescription>
        """
        XCTAssertThrowsError(try OPDS1Parser.parseOpenSearchTemplate(data: Data(xml.utf8), selfType: nil, baseURL: baseURL)) { error in
            guard case OPDSParserOpenSearchHelperError.searchDocumentIsInvalid = error else {
                return XCTFail("Expected OPDSParserOpenSearchHelperError.searchDocumentIsInvalid, got \(error)")
            }
        }
    }

    func testOPDS1AndOpenSearchNeverResolveExternalEntityFiles() throws {
        let secret = "WAVE6-XXE-SECRET"
        let secretURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave6-xxe-\(UUID().uuidString).txt")
        try Data(secret.utf8).write(to: secretURL)
        defer { try? FileManager.default.removeItem(at: secretURL) }

        let opdsXML = """
        <!DOCTYPE feed [
          <!ENTITY xxe SYSTEM "\(secretURL.absoluteString)">
        ]>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Catalog &xxe;</title>
        </feed>
        """
        let response = URLResponse(
            url: baseURL,
            mimeType: "application/atom+xml",
            expectedContentLength: -1,
            textEncodingName: "utf-8"
        )
        if let parsed = try? OPDS1Parser.parse(xmlData: Data(opdsXML.utf8), url: baseURL, response: response) {
            XCTAssertFalse(parsed.feed?.metadata.title.contains(secret) ?? false)
        }

        let searchXML = """
        <!DOCTYPE OpenSearchDescription [
          <!ENTITY xxe SYSTEM "\(secretURL.absoluteString)">
        ]>
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url type="application/atom+xml" template="https://example.com/search?q=&xxe;{searchTerms}"/>
        </OpenSearchDescription>
        """
        if let template = try? OPDS1Parser.parseOpenSearchTemplate(data: Data(searchXML.utf8), selfType: nil, baseURL: baseURL) {
            XCTAssertFalse(template.contains(secret))
        }
    }
}
