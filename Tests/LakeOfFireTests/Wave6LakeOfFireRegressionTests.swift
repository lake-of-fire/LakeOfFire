import Foundation
import XCTest
import LakeOfFireCore
import LakeOfFireContent

final class Wave6LakeOfFireRegressionTests: XCTestCase {
    func testGoogleSearchQueryHandlesMixedCaseGoogleHosts() {
        XCTAssertEqual(
            URL(string: "https://WWW.GOOGLE.COM/search?q=kanji+test")?.googleSearchQuery,
            "kanji test"
        )
        XCTAssertEqual(
            URL(string: "https://Google.co.jp/search?q=%E6%BC%A2%E5%AD%97")?.googleSearchQuery,
            "漢字"
        )
        XCTAssertNil(
            URL(string: "https://notgoogle.com/search?q=nope")?.googleSearchQuery
        )
    }

    func testHostDisplayNameStripsMixedCaseWWWPrefix() {
        XCTAssertEqual(URL(string: "https://WWW.Example.com/page")?.hostDisplayName, "Example.com")
        XCTAssertEqual(URL(string: "https://Www.nhk.or.jp")?.hostDisplayName, "nhk.or.jp")
        XCTAssertEqual(URL(string: "https://www.asahi.com")?.hostDisplayName, "asahi.com")
        XCTAssertEqual(URL(string: "https://example.com")?.hostDisplayName, "example.com")
        XCTAssertEqual(URL(string: "https://wwwexample.com")?.hostDisplayName, "wwwexample.com")
    }

    func testReaderTranscriptDocumentTimestampHandlesNonFiniteNegativeAndHugeValues() {
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(.nan), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(.infinity), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(-.infinity), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(-1.5), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(-0.0), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(0), "00:00:00.000")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(3661.5), "01:01:01.500")
        XCTAssertEqual(ReaderTranscriptDocument.timestamp(1e20), "2501999792:59:00.000")
    }
}
