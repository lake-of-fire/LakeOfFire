import Foundation
import XCTest
import ZIPFoundation
@testable import LakeOfFireReader

final class EPubZipArchiveTests: XCTestCase {
    func testZipToEPubPreservesPrefixCollidingNonASCIIAndNestedMimetypeEntries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EPubZipArchiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("<container/>".utf8)),
            ("text/text1.xhtml", Data("<html/>".utf8)),
            ("text/text_extra/text_extra_2.xhtml", Data("<html>2</html>".utf8)),
            ("OEBPS/第1章 テスト/page.xhtml", Data("<html>日本語</html>".utf8)),
            ("OEBPS/mimetype", Data("nested-resource".utf8)),
        ]

        for (relativePath, content) in files {
            let url = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: url)
        }

        let zipped = try XCTUnwrap(EPub.zipToEPub(directoryURL: root))
        let archive = try XCTUnwrap(Archive(data: zipped, accessMode: .read))

        var extracted: [String: Data] = [:]
        var entryCount = 0
        for entry in archive {
            entryCount += 1
            var data = Data()
            _ = try archive.extract(entry) { chunk in
                data.append(chunk)
            }
            extracted[entry.path] = data
        }

        XCTAssertEqual(entryCount, files.count)
        for (relativePath, expectedContent) in files {
            XCTAssertEqual(
                extracted[relativePath],
                expectedContent,
                "Expected EPUB archive to preserve entry '\(relativePath)'"
            )
        }
    }
}
