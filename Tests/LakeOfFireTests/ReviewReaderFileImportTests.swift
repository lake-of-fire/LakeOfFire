import Foundation
import XCTest
import SwiftCloudDrive
@testable import LakeOfFireContent

@MainActor
final class ReviewReaderFileImportTests: XCTestCase {
    private func fixture() async throws -> (URL, URL, CloudDrive) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-import-" + UUID().uuidString)
        let incoming = root.appendingPathComponent("incoming")
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let drive = try await CloudDrive(storage: .localDirectory(rootURL: library))
        return (incoming, drive.rootDirectory, drive)
    }
    private func install(_ url: URL, drive: CloudDrive) async throws -> URL {
        let path = try await ReaderFileImportStorage.install(fileURL: url, targetDirectory: .root, drive: drive)
        return try path.fileURL(forRoot: drive.rootDirectory)
    }
    func testIdenticalFileAtDifferentURLReusesExistingDestination() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.txt")
        let target = library.appendingPathComponent("book.txt")
        let bytes = Data("same document".utf8)
        try bytes.write(to: source)
        try bytes.write(to: target)
        let result = try await install(source, drive: drive)
        XCTAssertEqual(result.standardizedFileURL, target.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "txt" }.count,
            1
        )
    }
    func testRepeatedCollisionImportReusesThePreviouslyRenamedFile() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.txt")
        let original = library.appendingPathComponent("book.txt")
        try Data("original user file".utf8).write(to: original)
        try Data("different imported file".utf8).write(to: source)
        let first = try await install(source, drive: drive)
        let second = try await install(source, drive: drive)
        XCTAssertEqual(first.standardizedFileURL, second.standardizedFileURL)
        XCTAssertNotEqual(first.lastPathComponent, original.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: original), Data("original user file".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("different imported file".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "txt" }.count,
            2
        )
    }
    func testOccupiedCollisionNameIsNotOverwritten() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.txt")
        let original = library.appendingPathComponent("book.txt")
        try Data("original".utf8).write(to: original)
        try Data("imported".utf8).write(to: source)
        let collided = try await install(source, drive: drive)
        try Data("user changed renamed file".utf8).write(to: collided)
        let next = try await install(source, drive: drive)
        XCTAssertNotEqual(next.standardizedFileURL, collided.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: collided), Data("user changed renamed file".utf8))
        XCTAssertEqual(try Data(contentsOf: next), Data("imported".utf8))
    }
    func testNewFileAndSameURLControls() async throws {
        let (incoming, _, drive) = try await fixture()
        let source = incoming.appendingPathComponent("fresh.txt")
        let bytes = Data("fresh".utf8)
        try bytes.write(to: source)
        let result = try await install(source, drive: drive)
        XCTAssertEqual(try Data(contentsOf: result), bytes)
        let again = try await install(result, drive: drive)
        XCTAssertEqual(again.standardizedFileURL, result.standardizedFileURL)
    }
    func testMissingSourceDoesNotOverwriteAnExistingFile() async throws {
        let (incoming, library, drive) = try await fixture()
        let target = library.appendingPathComponent("missing.txt")
        try Data("keep".utf8).write(to: target)
        do {
            _ = try await install(incoming.appendingPathComponent("missing.txt"), drive: drive)
            XCTFail("A real I/O error must reach the caller")
        } catch {
            XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        }
    }

    func testIdenticalDirectoryAtDifferentURLReusesExistingDestination() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.epub", isDirectory: true)
        let target = library.appendingPathComponent("book.epub", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let mimetype = Data("application/epub+zip".utf8)
        let chapter = Data("<p>same</p>".utf8)
        try mimetype.write(to: source.appendingPathComponent("mimetype"))
        try mimetype.write(to: target.appendingPathComponent("mimetype"))
        try chapter.write(to: source.appendingPathComponent("chapter.xhtml"))
        try chapter.write(to: target.appendingPathComponent("chapter.xhtml"))

        let result = try await install(source, drive: drive)

        XCTAssertEqual(result.standardizedFileURL.path, target.standardizedFileURL.path)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                at: library,
                includingPropertiesForKeys: [.isDirectoryKey]
            ).filter { $0.lastPathComponent.hasPrefix("book") }.count,
            1
        )
        XCTAssertEqual(
            try Data(contentsOf: target.appendingPathComponent("chapter.xhtml")),
            chapter
        )
    }

    func testRepeatedDirectoryCollisionReusesPreviouslyRenamedDirectory() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.epub", isDirectory: true)
        let original = library.appendingPathComponent("book.epub", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("incoming".utf8).write(to: source.appendingPathComponent("chapter.xhtml"))
        try Data("original".utf8).write(to: original.appendingPathComponent("chapter.xhtml"))

        let first = try await install(source, drive: drive)
        let second = try await install(source, drive: drive)

        XCTAssertEqual(first.standardizedFileURL, second.standardizedFileURL)
        XCTAssertNotEqual(first.standardizedFileURL, original.standardizedFileURL)
        XCTAssertEqual(
            try Data(contentsOf: original.appendingPathComponent("chapter.xhtml")),
            Data("original".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: second.appendingPathComponent("chapter.xhtml")),
            Data("incoming".utf8)
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                at: library,
                includingPropertiesForKeys: [.isDirectoryKey]
            ).filter { $0.lastPathComponent.hasPrefix("book") }.count,
            2
        )
    }

    func testFileAndDirectoryWithSameNameAreNeverTreatedAsIdentical() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.epub", isDirectory: true)
        let occupiedFile = library.appendingPathComponent("book.epub")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("directory payload".utf8).write(
            to: source.appendingPathComponent("chapter.xhtml")
        )
        try Data("ordinary file".utf8).write(to: occupiedFile)

        let result = try await install(source, drive: drive)

        XCTAssertNotEqual(result.standardizedFileURL, occupiedFile.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: occupiedFile), Data("ordinary file".utf8))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: result.path,
                isDirectory: &isDirectory
            )
        )
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testFileSourceDoesNotReuseOccupiedDirectory() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("notes.txt")
        let occupiedDirectory = library.appendingPathComponent(
            "notes.txt",
            isDirectory: true
        )
        try Data("file payload".utf8).write(to: source)
        try FileManager.default.createDirectory(
            at: occupiedDirectory,
            withIntermediateDirectories: true
        )
        try Data("keep".utf8).write(
            to: occupiedDirectory.appendingPathComponent("nested.txt")
        )

        let result = try await install(source, drive: drive)

        XCTAssertNotEqual(result.standardizedFileURL, occupiedDirectory.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: result), Data("file payload".utf8))
        XCTAssertEqual(
            try Data(contentsOf: occupiedDirectory.appendingPathComponent("nested.txt")),
            Data("keep".utf8)
        )
    }

    func testSymlinkSourceIsRejectedInsteadOfImportingExternalAuthority() async throws {
        let (incoming, library, drive) = try await fixture()
        let outside = incoming.appendingPathComponent("outside.txt")
        let sourceLink = incoming.appendingPathComponent("book.txt")
        try Data("outside payload".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: sourceLink,
            withDestinationURL: outside
        )
        let entriesBefore = try Set(FileManager.default.contentsOfDirectory(
            at: library,
            includingPropertiesForKeys: nil
        ))

        do {
            _ = try await install(sourceLink, drive: drive)
            XCTFail("A symlink source must not be installed into the managed library")
        } catch {
        }

        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(
                at: library,
                includingPropertiesForKeys: nil
            )),
            entriesBefore
        )
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside payload".utf8))
    }

    func testExistingSymlinkDestinationIsNotReusedEvenWhenTargetBytesMatch() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.txt")
        let outside = incoming.appendingPathComponent("outside.txt")
        let occupiedLink = library.appendingPathComponent("book.txt")
        let payload = Data("same bytes".utf8)
        try payload.write(to: source)
        try payload.write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: occupiedLink,
            withDestinationURL: outside
        )

        let result = try await install(source, drive: drive)

        XCTAssertNotEqual(result.standardizedFileURL, occupiedLink.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: result), payload)
        XCTAssertEqual(try Data(contentsOf: outside), payload)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: occupiedLink.path
            ),
            outside.path
        )
    }

    func testStreamingDeduplicationHandlesMultiChunkFilesAndSameSizeLastByteDifference() async throws {
        let (incoming, library, drive) = try await fixture()
        let payloadSize = (64 * 1024 * 3) + 123
        var baseBytes = Data(repeating: 0x41, count: payloadSize)
        baseBytes[0] = 0x50
        baseBytes[payloadSize - 1] = 0x5A

        let target = library.appendingPathComponent("large.epub")
        let identicalSource = incoming.appendingPathComponent("large.epub")
        try baseBytes.write(to: target)
        try baseBytes.write(to: identicalSource)

        let reused = try await install(identicalSource, drive: drive)
        XCTAssertEqual(reused.standardizedFileURL, target.standardizedFileURL)

        // Same file size, differing only in the final byte across chunk boundaries.
        var modifiedBytes = baseBytes
        modifiedBytes[payloadSize - 1] = 0x5B
        try modifiedBytes.write(to: identicalSource)

        let collided = try await install(identicalSource, drive: drive)
        XCTAssertNotEqual(collided.standardizedFileURL, target.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: target), baseBytes)
        XCTAssertEqual(try Data(contentsOf: collided), modifiedBytes)

        // Repeated import of the modified multi-chunk file reuses the collision target.
        let reusedCollision = try await install(identicalSource, drive: drive)
        XCTAssertEqual(reusedCollision.standardizedFileURL, collided.standardizedFileURL)
    }

    func testReimportFindsLegacyNumberedCollisionWithoutReplacingEditedCopy() async throws {
        let (incoming, library, drive) = try await fixture()
        let bytes = Data(repeating: 0x41, count: 65_536 + 27)
        let source = incoming.appendingPathComponent("book.epub")
        let original = library.appendingPathComponent("book.epub")
        // Pre-streaming Reader formatted the first six hex digits of the low
        // 32 bits of stableHash(data:). This fixture spans two read chunks.
        let edited = library.appendingPathComponent("book (F17D88).epub")
        let prior = library.appendingPathComponent("book (F17D88-2).epub")
        try bytes.write(to: source)
        try bytes.write(to: prior)
        try Data("original".utf8).write(to: original)
        try Data("edited".utf8).write(to: edited)

        let reused = try await install(source, drive: drive)
        XCTAssertEqual(reused.standardizedFileURL, prior.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: edited), Data("edited".utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("book (CF0697).epub").path))
    }

    func testNewCollisionSkipsVacantLegacyNameAndReusesCurrentName() async throws {
        let (incoming, library, drive) = try await fixture()
        let source = incoming.appendingPathComponent("book.epub")
        try Data(repeating: 0x41, count: 65_536 + 27).write(to: source)
        try Data("original".utf8).write(to: library.appendingPathComponent("book.epub"))
        let installed = try await install(source, drive: drive)
        XCTAssertEqual(installed.lastPathComponent, "book (CF0697).epub")
        let reused = try await install(source, drive: drive)
        XCTAssertEqual(reused.standardizedFileURL, installed.standardizedFileURL)
    }

    func testLongExtensionKeepsCollisionTagAndCompleteCharacters() {
        let ext = "." + String(repeating: "あ", count: 84)
        let name = ReaderFileImportStorage.collisionFilename(
            baseName: "x", collisionHash: "ABCDEF", collision: 2, ext: ext
        )
        XCTAssertLessThanOrEqual(name.utf8.count, ReaderFileImportStorage.maxAPFSFilenameUTF8Bytes)
        XCTAssertTrue(name.hasPrefix("(ABCDEF-2)."))
        XCTAssertTrue(name.hasSuffix("あ"))
    }

    func testCollisionFilenameTruncatesLongJapaneseBaseNameWithinAPFSByteLimit() async throws {
        let (incoming, library, drive) = try await fixture()
        // 82 Japanese characters = 246 UTF-8 bytes; + ".epub" (5 bytes) = 251 bytes (valid on APFS),
        // so adding " (ABCDEF)" without truncation would exceed the 255-byte APFS limit.
        let longJapaneseBase = String(repeating: "あ", count: 82)
        let originalFilename = longJapaneseBase + ".epub"
        XCTAssertEqual(originalFilename.utf8.count, 251)

        let existing = library.appendingPathComponent(originalFilename)
        let incomingFile = incoming.appendingPathComponent(originalFilename)
        try Data("existing epub".utf8).write(to: existing)
        try Data("different epub".utf8).write(to: incomingFile)

        let installed = try await install(incomingFile, drive: drive)
        XCTAssertNotEqual(installed.standardizedFileURL, existing.standardizedFileURL)
        XCTAssertLessThanOrEqual(installed.lastPathComponent.utf8.count, ReaderFileImportStorage.maxAPFSFilenameUTF8Bytes)
        XCTAssertTrue(installed.lastPathComponent.hasSuffix(".epub"))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing epub".utf8))
        XCTAssertEqual(try Data(contentsOf: installed), Data("different epub".utf8))

        // Re-importing the same content reuses the truncated collision file cleanly.
        let reinstalled = try await install(incomingFile, drive: drive)
        XCTAssertEqual(reinstalled.standardizedFileURL, installed.standardizedFileURL)
    }
}
