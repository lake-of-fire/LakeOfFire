import XCTest
import SwiftUI
import Foundation
import SwiftUIDownloads
import SwiftUIWebView
import UniformTypeIdentifiers
@testable import LakeOfFireContent
@testable import LakeOfFireOPDS
@testable import LakeOfFireReader

private actor BookOpenSelectionGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func suspendIgnoringCancellation() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilSuspended() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

final class BookOpenSelectionOwnershipTests: XCTestCase {
    @MainActor
    func testLocalBookSelectionRevokesEditorOpenBeforeForwarding() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let editor = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in
                            await gate.suspendIgnoringCancellation()
                            events.append("editor-import-finished")
                            return true
                        },
                        loadContent: {
                            events.append("editor-load")
                            return true
                        },
                        navigate: { _ in events.append("editor-navigate") },
                        publishNavigation: { events.append("editor-publish") }
                    )
                )
            } catch {
                XCTFail("unexpected Editor open error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        var selectedKey: String? = "local-book"
        let selection = viewModel.localContentSelectionBinding(Binding(
            get: { selectedKey },
            set: { key in
                XCTAssertTrue(editor.isCancelled)
                selectedKey = key
                events.append("local-selection")
            }
        ))
        selection.wrappedValue = "local-book"
        await gate.release()
        await editor.value

        XCTAssertEqual(selection.wrappedValue, "local-book")
        XCTAssertEqual(events, ["local-selection", "editor-import-finished"])
    }

    @MainActor
    func testClearingLocalBookSelectionKeepsCurrentEditorOpen() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let editor = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in
                            await gate.suspendIgnoringCancellation()
                            return true
                        },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("editor-navigate")
                        },
                        publishNavigation: { events.append("editor-publish") }
                    )
                )
            } catch {
                XCTFail("unexpected Editor open error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        var selectedKey: String? = "local-book"
        let selection = viewModel.localContentSelectionBinding(Binding(
            get: { selectedKey },
            set: { selectedKey = $0 }
        ))
        selection.wrappedValue = nil
        await gate.release()
        await editor.value

        XCTAssertNil(selection.wrappedValue)
        XCTAssertFalse(editor.isCancelled)
        XCTAssertEqual(events, ["editor-navigate", "editor-publish"])
    }

    @MainActor
    func testOpeningTheAlreadySelectedPublicationDoesNotLoadASecondReader() {
        let selected = URL(string: "ebook://ebook/load/local/Books/selected.epub")!
        let another = URL(string: "ebook://ebook/load/local/Books/another.epub")!

        XCTAssertFalse(BookLibraryViewModel.shouldLoadNewReaderContent(
            selected,
            currentPageURL: selected
        ))
        XCTAssertTrue(BookLibraryViewModel.shouldLoadNewReaderContent(
            another,
            currentPageURL: selected
        ))
    }

    @MainActor
    func testEditorPickDecisionOpensUniqueLegacyCopyDespiteValidAcquisitionLink() {
        let title = "注文の多い料理店"
        let author = "宮沢賢治"
        let filename = "\(title) - \(author).epub"
        let downloadURL = URL(string: "https://catalog.example/")!.appendingPathComponent(filename)
        let publication = LakeOfFireReader.Publication(title: title, author: author, downloadURL: downloadURL)
        let legacy = bookFile(filename: filename, title: "\(title) - \(author)")
        let unrelated = bookFile(filename: "other.epub", title: title, author: "別人")
        let removed = bookFile(filename: "removed.epub", title: title, author: author)
        removed.isDeleted = true

        guard case let .openLocal(file) = BookLibraryRowAction.resolve(
            publication: publication,
            localFile: BookLibraryLocalCopies([legacy, unrelated, removed]).matching(publication),
            downloadIsReady: false
        ) else {
            return XCTFail("The author-qualified installed filename should open before offering the current download")
        }
        XCTAssertEqual(file.url, legacy.url)

        let missingAuthor = bookFile(filename: title + ".epub", title: title)
        guard case let .openLocal(file) = BookLibraryRowAction.resolve(
            publication: publication,
            localFile: BookLibraryLocalCopies([missingAuthor]).matching(publication),
            downloadIsReady: false
        ) else {
            return XCTFail("A unique exact-title EPUB should remain openable when its embedded author metadata is missing")
        }
        XCTAssertEqual(file.url, missingAuthor.url)

        guard case .openDownloaded = BookLibraryRowAction.resolve(
            publication: publication,
            localFile: BookLibraryLocalCopies([legacy]).matching(publication),
            downloadIsReady: true
        ) else {
            return XCTFail("The verified current acquisition should take priority")
        }
    }

    @MainActor
    func testEditorPickDecisionOffersGetForUninstalledOrAmbiguousCopies() {
        let link = URL(string: "https://catalog.example/book.epub")!
        let author = "芥川龍之介"
        var publication = LakeOfFireReader.Publication(title: "羅生門", author: author, downloadURL: link)
        let first = bookFile(filename: "first.epub", title: publication.title, author: author)
        let second = bookFile(filename: "second.epub", title: publication.title, author: author)

        for inventory in [[], [first, second]] {
            guard case .get = BookLibraryRowAction.resolve(
                publication: publication,
                localFile: BookLibraryLocalCopies(inventory).matching(publication),
                downloadIsReady: false
            ) else {
                return XCTFail("An unmatched current acquisition should offer Get")
            }
        }
        publication.downloadURL = nil
        guard case .openLocal = BookLibraryRowAction.resolve(
            publication: publication,
            localFile: BookLibraryLocalCopies([first]).matching(publication),
            downloadIsReady: false
        ) else {
            return XCTFail("One local file with matching title and author should be openable without a current acquisition")
        }
        guard case .unavailable = BookLibraryRowAction.resolve(
            publication: publication,
            localFile: BookLibraryLocalCopies([first, second]).matching(publication),
            downloadIsReady: false
        ) else {
            return XCTFail("An ambiguous local-only publication must remain read-only")
        }
    }

    @MainActor
    func testEditorPickPrefersRecordedSourceAndRejectsSameFilenameFromAnotherAcquisition() {
        let source = URL(string: "https://catalog.example/book.epub?edition=one#cover")!
        let publication = LakeOfFireReader.Publication(title: "星", author: "作者", downloadURL: source)
        let exact = bookFile(filename: "renamed.epub", title: "A locally edited title")
        exact.sourceDownloadURL = URL(string: "https://catalog.example/book.epub?edition=one")!
        let otherEdition = bookFile(filename: "book.epub", title: publication.title)
        otherEdition.sourceDownloadURL = URL(string: "https://catalog.example/book.epub?edition=two")!

        XCTAssertEqual(BookLibraryLocalCopies([exact, otherEdition]).matching(publication)?.url, exact.url)
        XCTAssertNil(BookLibraryLocalCopies([otherEdition]).matching(publication))
    }

    @MainActor
    func testEditorPickLegacyMatchingKeepsTitleAndAuthorDisambiguation() {
        let source = URL(string: "https://catalog.example/book.epub")!
        let publication = LakeOfFireReader.Publication(title: "星", author: "作者", downloadURL: source)
        let genericFilename = bookFile(filename: "book.epub", title: "book")
        let anotherAuthor = bookFile(filename: "other.epub", title: publication.title, author: "別人")
        let expected = bookFile(filename: "renamed.epub", title: publication.title, author: "作者")

        XCTAssertNil(BookLibraryLocalCopies([genericFilename, anotherAuthor]).matching(publication))
        XCTAssertEqual(
            BookLibraryLocalCopies([genericFilename, anotherAuthor, expected]).matching(publication)?.url,
            expected.url
        )
    }

    @MainActor
    func testSameTitleFromDifferentAuthorsNeedsAuthorEvidenceInTheCatalog() {
        let alice = LakeOfFireReader.Publication(
            title: "星", author: "作者一", downloadURL: URL(string: "https://catalog.example/first.epub")!
        )
        let bob = LakeOfFireReader.Publication(
            title: "星", author: "作者二", downloadURL: URL(string: "https://catalog.example/second.epub")!
        )
        let legacy = bookFile(filename: "星.epub", title: alice.title)

        let unidentified = BookLibraryLocalCopies([legacy], publications: [alice, bob])
        XCTAssertNil(unidentified.matching(alice))
        XCTAssertNil(unidentified.matching(bob))

        legacy.author = "作者一"
        let identified = BookLibraryLocalCopies([legacy], publications: [alice, bob])
        XCTAssertEqual(identified.matching(alice)?.url, legacy.url)
        XCTAssertNil(identified.matching(bob))
    }

    @MainActor
    func testUnverifiedManagedSlotsNeverBecomeLegacyOpenActions() {
        let source = URL(string: "https://catalog.example/book.epub")!
        let publication = LakeOfFireReader.Publication(title: "星", author: "作者", downloadURL: source)
        let current = bookFile(filename: "book.epub", title: publication.title)
        let other = bookFile(filename: "book.epub", title: publication.title)
        let localRoot = URL(string: "ebook://ebook/load/local/Books/")!
        let cloudRoot = URL(string: "reader-file://file/load/icloud/Books/")!
        current.url = localRoot.appendingPathComponent("manabi-downloads-v1")
            .appendingPathComponent(String(repeating: "a", count: 64)).appendingPathComponent("book.epub")
        current.sourceDownloadURL = source
        other.url = cloudRoot.appendingPathComponent("manabi-downloads-v1")
            .appendingPathComponent(String(repeating: "b", count: 64)).appendingPathComponent("book.epub")

        let localCopy = BookLibraryLocalCopies([current, other]).matching(publication)
        guard case .get = BookLibraryRowAction.resolve(
            publication: publication, localFile: localCopy, downloadIsReady: false
        ) else { return XCTFail("An unverified managed slot must offer Get") }
        guard case .downloading = BookLibraryRowAction.resolve(
            publication: publication, localFile: localCopy, downloadIsActive: true, downloadIsReady: true
        ) else { return XCTFail("An active replacement must show its transfer control despite stale readiness") }
        guard case .openDownloaded = BookLibraryRowAction.resolve(
            publication: publication, localFile: localCopy, downloadIsReady: true
        ) else { return XCTFail("A verified managed slot should still open through the acquisition") }

        let legacy = bookFile(filename: "book.epub", title: publication.title)
        legacy.url = localRoot.appendingPathComponent("manabi-downloads-v1")
            .appendingPathComponent("my-books").appendingPathComponent("book.epub")
        XCTAssertEqual(BookLibraryLocalCopies([current, other, legacy]).matching(publication)?.url, legacy.url)
    }

    @MainActor
    private func bookFile(filename: String, title: String, author: String = "") -> ContentFile {
        let file = ContentFile()
        file.url = URL(string: "ebook://ebook/load/local/Books/")!.appendingPathComponent(filename)
        file.title = title
        file.author = author
        return file
    }

    @MainActor
    func testCatalogRepairsUnreceiptedExistingBytesBeforeImmediateImport() async throws {
        try await withCatalogDownload { download, controller, payload in
            try Data("unadmitted retained bytes".utf8).write(to: download.localDestination)
            let exists = await download.existsLocally()
            let readyBeforeRepair = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(exists)
            XCTAssertFalse(readyBeforeRepair)

            await controller.ensureDownloaded(download: download)

            let readyAfterRepair = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(download.isFinishedProcessing)
            XCTAssertFalse(download.isFailed)
            XCTAssertTrue(readyAfterRepair)
            XCTAssertEqual(try Data(contentsOf: download.localDestination), payload)
        }
    }

    @MainActor
    func testOpenWithAnUnverifiedCatalogFileReportsUnavailableWithoutNavigating() async throws {
        try await withCatalogDownload { download, _, payload in
            try payload.write(to: download.localDestination)
            var didNavigate = false
            do {
                try await BookLibraryViewModel.openDownloaded(
                    download: download,
                    readerFileManager: ReaderFileManager(),
                    readerContent: ReaderContent(),
                    navigator: WebViewNavigator(),
                    readerModeViewModel: ReaderModeViewModel(),
                    shouldOpen: { true },
                    onNavigateToReader: { didNavigate = true }
                )
                XCTFail("An unverified download must fail visibly")
            } catch let error as BookSelectionError {
                XCTAssertEqual(error, .downloadUnavailable)
            }
            XCTAssertFalse(didNavigate)
        }
    }

    @MainActor
    func testCatalogRepairsReplacedInstalledBytesInsteadOfTrustingPathPresence() async throws {
        try await withCatalogDownload { download, controller, payload in
            await controller.ensureDownloaded(download: download)
            let initiallyReady = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(initiallyReady, "The real controller must install and certify the fixture first")

            try Data("replacement bytes".utf8).write(to: download.localDestination, options: .atomic)
            let exists = await download.existsLocally()
            let readyBeforeRepair = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(exists)
            XCTAssertFalse(readyBeforeRepair)

            await controller.ensureDownloaded(download: download)

            let readyAfterRepair = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(readyAfterRepair)
            XCTAssertEqual(try Data(contentsOf: download.localDestination), payload)
        }
    }

    @MainActor
    func testCatalogFailedTransferKeepsRetainedReceiptRetryable() async throws {
        try await withCatalogDownload { download, controller, payload in
            await controller.ensureDownloaded(download: download)
            let initiallyReady = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(initiallyReady)
            try FileManager.default.removeItem(at: download.url)

            // A real failed replacement retains the preceding installed file.
            await controller.download(download)
            let verifiedAfterFailure = await download.hasVerifiedInstalledArtifact()
            let readyAfterFailure = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertTrue(download.isFailed)
            XCTAssertTrue(verifiedAfterFailure)
            XCTAssertFalse(readyAfterFailure)

            try payload.write(to: download.url)
            await controller.ensureDownloaded(download: download)

            let readyAfterRetry = await ReaderFileManager.isDownloadReadyForImport(download)
            XCTAssertFalse(download.isFailed)
            XCTAssertTrue(readyAfterRetry)
        }
    }

    @MainActor
    func testCatalogCompressedCandidateIsNotAnImmediatelyImportableFile() async throws {
        try await withCatalogDownload { download, _, _ in
            let compressed = Downloadable(
                url: download.url.appendingPathExtension("br"),
                name: "Compressed catalog book",
                localDestination: download.localDestination,
                metadataStore: download.metadataStore
            )
            try Data("retained compressed candidate".utf8).write(to: compressed.compressedFileURL)
            let exists = await compressed.existsLocally()
            let ready = await ReaderFileManager.isDownloadReadyForImport(compressed)
            XCTAssertTrue(exists)
            XCTAssertFalse(ready)
            XCTAssertFalse(FileManager.default.fileExists(atPath: compressed.localDestination.path))
        }
    }

    @MainActor
    private func withCatalogDownload(
        verify: @MainActor (Downloadable, DownloadController, Data) async throws -> Void
    ) async throws {
        let identifier = "catalog-download-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        let session = URLSession(configuration: .ephemeral)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: root)
        }
        let payload = Data("original catalog download bytes".utf8)
        let source = root.appendingPathComponent("source.epub")
        try payload.write(to: source)
        let download = Downloadable(
            url: source,
            name: "Catalog book",
            localDestination: root.appendingPathComponent("installed.epub"),
            metadataStore: UserDefaultsDownloadableMetadataStore(
                userDefaults: defaults, metadataCacheNamespace: identifier
            )
        )
        download.shouldCheckForUpdates = false
        let controller = DownloadController(session: session)
        try await verify(download, controller, payload)
    }

    @MainActor
    func testOPDS2RelationlessImagesUseDocumentOrderAndFinalDocumentBase() throws {
        let document = try catalogDocument(#"""
        {"metadata":{"title":"Ordinary OPDS2 book"},"images":[
          {"href":"covers/first.jpg","type":"image/jpeg","width":800,"height":1200},
          {"href":"covers/larger.png","type":"image/png","width":1600,"height":2400}]}
        """#)
        let images = try XCTUnwrap(document.publication?.images)
        XCTAssertEqual(images.count, 2)
        XCTAssertTrue(images.allSatisfy { $0.rels.isEmpty })
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        XCTAssertEqual(books.first?.coverURL?.absoluteString,
            "https://cdn.example/releases/v2/covers/first.jpg")
    }

    @MainActor
    func testOPDS2RelationlessImagesNeverReplaceExistingCoverPriorities() throws {
        let image = #"{"href":"image.png","rel":"http://opds-spec.org/image"}"#
        let thumbnail = #"{"href":"thumbnail.png","rel":"http://opds-spec.org/image/thumbnail"}"#
        let cover = #"{"href":"cover.png","rel":"cover"}"#
        for (tagged, expected) in [
            ([thumbnail], "thumbnail.png"),
            ([thumbnail, image], "image.png"),
            ([thumbnail, image, cover], "cover.png"),
        ] {
            let document = try catalogDocument("""
            {"metadata":{"title":"Priority"},"images":[{"href":"unrelated-first.png"},
             \(tagged.joined(separator: ","))]}
            """)
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            XCTAssertEqual(books.first?.coverURL?.lastPathComponent, expected)
        }
    }

    @MainActor
    func testOPDS2ImageFallbackLeavesAbsentAndEmptyImagesWithoutACover() throws {
        for images in ["", ",\"images\":[]"] {
            let document = try catalogDocument("{\"metadata\":{\"title\":\"No cover\"}\(images)}")
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            XCTAssertEqual(books.map(\.title), ["No cover"])
            XCTAssertNil(books.first?.coverURL)
        }
    }

    @MainActor
    func testOPDS2AcquisitionAliasesReachCanonicalRelationsAndReaderDownloads() throws {
        for (alias, canonical) in [("acquisition", LinkRelation.opdsAcquisition),
                                   ("download", LinkRelation.opdsAcquisitionOpenAccess)] {
            for relationJSON in ["\"\(alias)\"", "[\"alternate\",\"\(alias)\"]"] {
                let document = try catalogDocument("""
                {"metadata":{"title":"Alias book"},"links":[{"href":"../books/alias.epub",
                 "rel":\(relationJSON)}]}
                """)
                let publication = try XCTUnwrap(document.publication)
                let acquisition = try XCTUnwrap(publication.links.first(withRel: canonical))
                XCTAssertTrue(acquisition.rels.contains(canonical))
                XCTAssertTrue(acquisition.rels.contains(where: \.isOPDSAcquisition))
                let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                    in: document, relativeTo: catalogRequestURL))
                XCTAssertEqual(books.map(\.title), ["Alias book"])
                XCTAssertEqual(books.first?.downloadURL?.absoluteString,
                    "https://cdn.example/releases/books/alias.epub")
            }
        }
    }

    @MainActor
    func testExtensionlessOPDSAcquisitionKeepsDeclaredTypeAndSignedLocator() throws {
        let href = "../download/42?signature=a%2Fb+%2523"
        let documents = [
            try catalogDocument("""
            {"metadata":{"title":"Signed book"},"links":[
                {"href":"\(href)","rel":"download","type":"application/epub+zip"}]}
            """),
            try catalogDocument("""
            <entry xmlns="http://www.w3.org/2005/Atom"><title>Signed book</title>
              <link href="\(href)" rel="http://opds-spec.org/acquisition/open-access" type="application/epub+zip"/>
            </entry>
            """, atom: true),
        ]
        for document in documents {
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            let book = try XCTUnwrap(books.first)
            XCTAssertEqual(book.downloadURL?.absoluteString,
                           "https://cdn.example/releases/download/42?signature=a%2Fb+%2523")
            XCTAssertEqual(book.downloadMediaType, "application/epub+zip")
        }
    }

    @MainActor
    func testOPDS2AliasSpellingsKeepGenericAcquisitionPriority() throws {
        for generic in ["acquisition", LinkRelation.opdsAcquisition.string] {
            for openAccess in ["download", LinkRelation.opdsAcquisitionOpenAccess.string] {
                let document = try catalogDocument("""
                {"metadata":{"title":"Feed"},"publications":[{"metadata":{"title":"Priority"},
                  "links":[{"href":"open.epub","rel":"\(openAccess)"},
                           {"href":"generic.epub","rel":"\(generic)"}]}]}
                """)
                let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                    in: document, relativeTo: catalogRequestURL))
                XCTAssertEqual(books.first?.downloadURL?.lastPathComponent, "generic.epub")
            }
        }
    }

    @MainActor
    func testOPDS2AliasNormalizationPreservesRestrictedCustomAndLookalikeRelations() throws {
        let relations = ["buy", "borrow", "preview", "subscribe", "download-preview", "download/preview",
                         "downloaded", "acquisition-extra", "acquisition/open-access", " download ",
                         "https://custom.example/download"]
        for relation in relations {
            let document = try catalogDocument("""
            {"metadata":{"title":"Not a direct download"},"links":[{"href":"not-full.epub",
             "rel":["alternate","\(relation)"]}]}
            """)
            let parsedRelations = try XCTUnwrap(document.publication?.links.first?.rels)
            XCTAssertEqual(parsedRelations, [.alternate, LinkRelation(relation)], relation)
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            XCTAssertNil(books.first?.downloadURL, relation)
        }
    }

    @MainActor
    func testShortAcquisitionAliasesDoNotChangeAtomOrDirectRelationConstruction() throws {
        for alias in ["acquisition", "download"] {
            let document = try catalogDocument("""
            <entry xmlns="http://www.w3.org/2005/Atom"><title>Custom Atom role</title>
              <link href="custom.epub" rel="\(alias)"/>
            </entry>
            """, atom: true)
            let link = try XCTUnwrap(document.publication?.links.first)
            XCTAssertEqual(link.rels, [LinkRelation(alias)])
            XCTAssertFalse(LinkRelation(alias).isOPDSAcquisition)
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            XCTAssertNil(books.first?.downloadURL)
        }
    }

    @MainActor
    func testCatalogNavigationCyclesStopBeforeRepeatingARequest() async throws {
        for kind in ["self", "fragment", "two-documents"] {
            let fixture = catalogLoadingFixture()
            let first = fixture.url("first.json"), second = fixture.url("second.json")
            fixture.set(.document(catalogNavigation(kind == "two-documents" ? second :
                (kind == "fragment" ? first.appending(fragment: "another-position") : first))), at: first)
            if kind == "two-documents" {
                fixture.set(.document(catalogNavigation(first)), at: second)
            }
            let result = await BookLibraryViewModel.fetchPublications(from: first, session: fixture.session)
            XCTAssertTrue(result.0.isEmpty)
            XCTAssertNotNil(result.1)
            XCTAssertEqual(fixture.requests, kind == "two-documents" ? [first, second] : [first], kind)
        }
    }

    @MainActor
    func testCatalogQueriesRemainDistinctAndFiniteChainsHaveNoArbitraryLimit() async throws {
        let fixture = catalogLoadingFixture()
        let urls = (0..<20).map { fixture.url("catalog.json?cursor=\($0)") }
        for index in urls.indices {
            fixture.set(.document(index == urls.count - 1 ? catalogBook("Reached book") :
                catalogNavigation(urls[index + 1])), at: urls[index])
        }
        let result = await BookLibraryViewModel.fetchPublications(from: urls[0], session: fixture.session)
        XCTAssertEqual(result.0.map(\.title), ["Reached book"])
        XCTAssertEqual(result.0.first?.downloadURL?.lastPathComponent, "full.epub")
        XCTAssertNil(result.1)
        XCTAssertEqual(fixture.requests, urls)
    }

    @MainActor
    func testCatalogFinalResponseAliasesCannotReenterAnAlreadyLoadedDocument() async throws {
        let fixture = catalogLoadingFixture()
        let first = fixture.url("first.json"), alias = fixture.url("actual.json")
        let second = fixture.url("second.json"), unwanted = fixture.url("unwanted.json")
        fixture.set(.document(catalogNavigation(second), finalURL: alias), at: first)
        fixture.set(.document(catalogNavigation(unwanted), finalURL: alias), at: second)
        let result = await BookLibraryViewModel.fetchPublications(from: first, session: fixture.session)
        XCTAssertTrue(result.0.isEmpty)
        XCTAssertNotNil(result.1)
        XCTAssertEqual(fixture.requests, [first, second],
            "Controlled response metadata proves final-document identity, not actual HTTP redirect delivery")
    }

    @MainActor
    func testCancellingCatalogRefreshStopsItsNativeRequestAndAllowsSameURLRetry() async throws {
        let fixture = catalogLoadingFixture()
        let url = fixture.url("held.json")
        let started = expectation(description: "Native catalog request started")
        let stopped = expectation(description: "Native catalog request stopped")
        fixture.set(.held(started: started, stopped: stopped), at: url)
        let model = BookLibraryViewModel(opdsURL: url)
        model.publicationFetcher = { await BookLibraryViewModel.fetchPublications(from: $0, session: fixture.session) }
        let operation = Task { @MainActor in await model.fetchAllData() }
        fixture.operations.append(operation)
        await fulfillment(of: [started], timeout: 5)
        operation.cancel()
        let stoppedResult = await XCTWaiter.fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(stoppedResult, .completed,
            "Cancellation must stop the native request before its transport timeout")
        guard stoppedResult == .completed else {
            fixture.session.invalidateAndCancel()
            await operation.value
            return
        }
        await operation.value
        XCTAssertEqual(fixture.requests, [url])
        XCTAssertTrue(model.editorsPicks.isEmpty)
        XCTAssertNil(model.errorMessage)

        fixture.set(.document(catalogBook("Retry book")), at: url)
        await model.fetchAllData()
        XCTAssertEqual(model.editorsPicks.map(\.title), ["Retry book"])
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(fixture.requests, [url, url])
    }

    @MainActor
    func testCancelledCatalogEntrantNeverStartsARequest() async {
        let fixture = catalogLoadingFixture()
        let operation = Task { @MainActor in
            let result = await BookLibraryViewModel.fetchPublications(
                from: fixture.url("unused.json"), session: fixture.session)
            XCTAssertTrue(result.0.isEmpty)
            XCTAssertNil(result.1)
        }
        fixture.operations.append(operation)
        operation.cancel()
        await operation.value
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    @MainActor
    func testAsyncCatalogParserRetainsHTTPAndPartialDocumentAdmission() async throws {
        let fixture = catalogLoadingFixture()
        for status in [503, 206] {
            let url = fixture.url("status-\(status).json")
            fixture.set(.document(catalogBook("Must not be admitted"), status: status), at: url)
            do {
                _ = try await OPDSParser.parseURL(url: url, session: fixture.session)
                XCTFail("A complete-looking body cannot waive HTTP status \(status)")
            } catch OPDSParserError.httpStatus(let actual) {
                XCTAssertEqual(actual, status)
                XCTAssertEqual(status, 503)
            } catch OPDSParserError.partialDocument {
                XCTAssertEqual(status, 206)
            }
        }
    }

    @MainActor
    private func catalogLoadingFixture() -> BookCatalogLoadingFixture {
        let fixture = BookCatalogLoadingFixture()
        addTeardownBlock { @MainActor in await fixture.close() }
        return fixture
    }

    private func catalogNavigation(_ target: URL) -> String {
        "{\"metadata\":{\"title\":\"Catalog\"},\"navigation\":[{\"title\":\"All Books\",\"href\":\"\(target.absoluteString)\"}]}"
    }

    private func catalogBook(_ title: String) -> String {
        "{\"metadata\":{\"title\":\"\(title)\"},\"links\":[{\"href\":\"full.epub\",\"rel\":\"http://opds-spec.org/acquisition/open-access\"}]}"
    }

    @MainActor
    func testMangaCatalogSkipsUnsupportedAcquisitionsAndKeepsDuplicateTitlesDistinct() throws {
        let document = try catalogDocument(#"""
        {"metadata":{"title":"Manga"},"publications":[
          {"metadata":{"title":"同じ題名","author":["作者一"]},"links":[
            {"href":"book.epub","type":"application/epub+zip","rel":"acquisition"},
            {"href":"wrong.zip","type":"application/pdf","rel":"acquisition"},
            {"href":"first.zip","type":"application/zip","rel":"acquisition"}]},
          {"metadata":{"title":"同じ題名","author":["作者二"]},"links":[
            {"href":"second.ZIP","type":"application/octet-stream","rel":"acquisition"}]},
          {"metadata":{"title":"同じ題名","author":["作者三"]},"links":[
            {"href":"unsupported.pdf","type":"application/pdf","rel":"acquisition"}]}
        ]}
        """#)
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL, requiresEPUB: false, alternateFileTypes: [.zip]
        ))

        XCTAssertEqual(books.map { $0.downloadURL?.lastPathComponent }, ["first.zip", "second.ZIP", nil])
        XCTAssertEqual(Set(books.map(\.id)).count, 3)
    }

    @MainActor
    func testStandaloneJSONCatalogEntryKeepsOpenAccessDownloadAndMetadata() throws {
        let document = try catalogDocument(#"""
        {"metadata":{"title":"Standalone","author":["First","Second"],
          "published":"2020-01-02","description":"Summary","subtitle":"Fallback"},
         "links":[{"href":"../books/full.epub?edition=1%202#start",
                   "rel":"http://opds-spec.org/acquisition/open-access"}],
         "images":[{"href":"images/front.png","rel":"http://opds-spec.org/image"}]}
        """#)
        XCTAssertNotNil(document.publication, "Exercise the selected parser's standalone route")
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(book.title, "Standalone")
        XCTAssertEqual(book.author, "First, Second")
        XCTAssertEqual(book.summary, "Summary")
        XCTAssertEqual(book.publicationDate?.timeIntervalSince1970, 1_577_923_200)
        XCTAssertEqual(book.coverURL?.absoluteString, "https://cdn.example/releases/v2/images/front.png")
        XCTAssertEqual(book.downloadURL?.absoluteString,
            "https://cdn.example/releases/books/full.epub?edition=1%202#start")
    }

    @MainActor
    func testStandaloneAtomCatalogEntryKeepsItsScopedBaseAndOpenAccessDownload() throws {
        let document = try catalogDocument("""
        <entry xmlns="http://www.w3.org/2005/Atom" xml:base="../books/">
          <title>Atom book</title><author><name>Writer</name></author>
          <summary>Atom summary</summary>
          <link href="cover.png" rel="cover"/>
          <link xml:base="files/" href="full.epub" rel="http://opds-spec.org/acquisition/open-access"/>
        </entry>
        """, atom: true)
        XCTAssertNotNil(document.publication)
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        XCTAssertEqual(books.map(\.title), ["Atom book"])
        XCTAssertEqual(books.first?.summary, "Atom summary")
        XCTAssertEqual(books.first?.coverURL?.absoluteString, "https://cdn.example/releases/books/cover.png")
        XCTAssertEqual(books.first?.downloadURL?.absoluteString,
            "https://cdn.example/releases/books/files/full.epub")
    }

    @MainActor
    func testCatalogFeedKeepsGenericAcquisitionCoverAndPublicationOrder() throws {
        let document = try catalogDocument(#"""
        {"metadata":{"title":"Catalog"},"publications":[
          {"metadata":{"title":"First"},"links":[
            {"href":"open.epub","rel":"http://opds-spec.org/acquisition/open-access"},
            {"href":"generic.epub","rel":"http://opds-spec.org/acquisition"}],
           "images":[{"href":"thumb.png","rel":"http://opds-spec.org/image/thumbnail"},
                     {"href":"image.png","rel":"http://opds-spec.org/image"},
                     {"href":"cover.png","rel":"cover"}]},
          {"metadata":{"title":"Second"},"links":[
            {"href":"purchase","rel":"http://opds-spec.org/acquisition/buy"},
            {"href":"full.epub","rel":["alternate","http://opds-spec.org/acquisition/open-access"]}]}]}
        """#)
        XCTAssertEqual(document.feed?.publications.count, 2)
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        XCTAssertEqual(books.map(\.title), ["First", "Second"])
        XCTAssertEqual(books[0].downloadURL?.lastPathComponent, "generic.epub")
        XCTAssertEqual(books[0].coverURL?.lastPathComponent, "cover.png")
        XCTAssertEqual(books[1].downloadURL?.lastPathComponent, "full.epub")
    }

    @MainActor
    func testRestrictedCatalogEntriesNeverBecomeFullBookDownloads() throws {
        for relation in ["buy", "borrow", "sample", "subscribe", "open-access-preview", "open-access/preview"] {
            let document = try catalogDocument("""
            {"metadata":{"title":"Restricted"},"links":[{"href":"restricted.epub",
             "rel":"http://opds-spec.org/acquisition/\(relation)"}]}
            """)
            let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
            XCTAssertEqual(books.map(\.title), ["Restricted"])
            XCTAssertNil(books.first?.downloadURL, relation)
        }
    }

    @MainActor
    func testGroupedJSONCatalogBooksReachTheLoaderWithoutFollowingNavigation() async throws {
        let body = #"""
        {"metadata":{"title":"Grouped catalog"},
         "links":[{"rel":"self","href":"catalog.json"}],
         "groups":[
           {"metadata":{"title":"Navigation"},
            "navigation":[{"title":"All Books","href":"unneeded.json"}]},
           {"metadata":{"title":"First shelf"},"publications":[
             {"metadata":{"title":"First","author":"Writer","description":"Summary"},
              "links":[{"href":"../books/first.epub","rel":"download"}],
              "images":[{"href":"covers/first.png","type":"image/png"}]},
             {"metadata":{"title":"Second"},
              "links":[{"href":"second.epub","rel":"acquisition"}]}]},
           {"metadata":{"title":"Second shelf"},"publications":[
             {"metadata":{"title":"Restricted"},
              "links":[{"href":"purchase","rel":"buy"}]}]}]}
        """#
        let document = try catalogDocument(body)
        let feed = try XCTUnwrap(document.feed)
        XCTAssertTrue(feed.publications.isEmpty)
        XCTAssertEqual(feed.groups.map { $0.publications.count }, [0, 2, 1])
        let mapped = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        XCTAssertEqual(mapped.map(\.title), ["First", "Second", "Restricted"])
        XCTAssertEqual(mapped[0].author, "Writer")
        XCTAssertEqual(mapped[0].summary, "Summary")
        XCTAssertEqual(mapped[0].downloadURL?.absoluteString,
            "https://cdn.example/releases/books/first.epub")
        XCTAssertEqual(mapped[0].coverURL?.absoluteString,
            "https://cdn.example/releases/v2/covers/first.png")
        XCTAssertNil(mapped[2].downloadURL)

        let fixture = catalogLoadingFixture()
        let requestedURL = fixture.url("grouped.json")
        fixture.set(.document(body,
            finalURL: URL(string: "https://cdn.example/releases/v2/document.json")!),
            at: requestedURL)
        let result = await BookLibraryViewModel.fetchPublications(
            from: requestedURL, session: fixture.session)
        XCTAssertNil(result.1)
        XCTAssertEqual(result.0.map(\.title), ["First", "Second", "Restricted"])
        XCTAssertEqual(result.0.first?.downloadURL, mapped.first?.downloadURL)
        XCTAssertEqual(fixture.requests, [requestedURL],
            "Already parsed publications must not be discarded for a navigation request")
    }

    @MainActor
    func testGroupedAtomBooksKeepTopLevelBooksAndScopedAcquisitionURLs() throws {
        let document = try catalogDocument("""
        <feed xmlns="http://www.w3.org/2005/Atom" xml:base="../books/">
          <title>Grouped Atom catalog</title><id>urn:catalog:grouped</id>
          <updated>2026-01-01T00:00:00Z</updated>
          <author><name>Feed author</name></author>
          <entry><title>Grouped first</title><id>urn:book:grouped-first</id>
            <updated>2026-01-01T00:00:00Z</updated>
            <link rel="collection" title="First shelf" href="shelves/first"/>
            <link rel="http://opds-spec.org/acquisition/open-access" href="first.epub"/>
          </entry>
          <entry><title>Top level</title><id>urn:book:top-level</id>
            <updated>2026-01-01T00:00:00Z</updated>
            <link rel="http://opds-spec.org/acquisition" href="top.epub"/>
          </entry>
          <entry><title>Grouped second</title><id>urn:book:grouped-second</id>
            <updated>2026-01-01T00:00:00Z</updated>
            <link rel="http://opds-spec.org/group" title="Second shelf" href="shelves/second"/>
            <link xml:base="editions/" rel="http://opds-spec.org/acquisition/open-access" href="second.epub"/>
          </entry>
        </feed>
        """, atom: true)
        let feed = try XCTUnwrap(document.feed)
        XCTAssertEqual(feed.publications.map(\.metadata.title), ["Top level"])
        XCTAssertEqual(feed.groups.map { $0.publications.count }, [1, 1])
        let books = try XCTUnwrap(BookLibraryViewModel.mappedPublications(
            in: document, relativeTo: catalogRequestURL))
        XCTAssertEqual(books.map(\.title), ["Top level", "Grouped first", "Grouped second"])
        XCTAssertEqual(books.map(\.author), ["Feed author", "Feed author", "Feed author"])
        XCTAssertEqual(books.compactMap { $0.downloadURL?.absoluteString }, [
            "https://cdn.example/releases/books/top.epub",
            "https://cdn.example/releases/books/first.epub",
            "https://cdn.example/releases/books/editions/second.epub"
        ])
    }

    @MainActor
    func testEmptyAndNavigationOnlyGroupsDoNotBecomePublicationLists() throws {
        for groups in [
            #"[]"#,
            #"[{"metadata":{"title":"Empty shelf"},"publications":[]}]"#,
            #"[{"metadata":{"title":"Navigation"},"navigation":[{"title":"All Books","href":"all.json"}]}]"#
        ] {
            let document = try catalogDocument("""
            {"metadata":{"title":"No books"},"groups":\(groups)}
            """)
            XCTAssertNil(BookLibraryViewModel.mappedPublications(
                in: document, relativeTo: catalogRequestURL))
        }
    }

    @MainActor
    func testNavigationAndEmptyCatalogsRemainWithExistingLoader() throws {
        for body in [
            #"{"metadata":{"title":"Navigation"},"navigation":[{"href":"all.json","title":"All Books"}]}"#,
            #"{"metadata":{"title":"Empty"},"publications":[]}"#,
        ] {
            let document = try catalogDocument(body)
            XCTAssertNil(BookLibraryViewModel.mappedPublications(in: document, relativeTo: catalogRequestURL))
        }
    }

    private var catalogRequestURL: URL { URL(string: "https://requested.example/catalog/index.json")! }

    private func catalogDocument(_ body: String, atom: Bool = false) throws -> ParseData {
        // Supply actual response metadata to the shipping parser. This proves
        // final-document/scoped URL resolution, not an HTTP redirect transport.
        let response = URLResponse(url: URL(string: "https://cdn.example/releases/v2/document.json")!,
            mimeType: nil, expectedContentLength: body.utf8.count, textEncodingName: "utf-8")
        if atom {
            return try OPDS1Parser.parse(xmlData: Data(body.utf8), url: catalogRequestURL, response: response)
        }
        return try OPDS2Parser.parse(jsonData: Data(body.utf8), url: catalogRequestURL, response: response)
    }

    @MainActor
    func testRepeatedTapForTheSameEditorPickKeepsItsInFlightSelection() async throws {
        let viewModel = BookLibraryViewModel()
        let publication = LakeOfFireReader.Publication(title: "Book")
        let gate = BookOpenSelectionGate()
        var firstSelectionStayedCurrent = false
        var duplicateStarted = false
        let first = try XCTUnwrap(viewModel.startOpenSelection(for: publication) { selection in
            await gate.suspendIgnoringCancellation()
            firstSelectionStayedCurrent = viewModel.isCurrentOpenSelection(selection)
        })
        await gate.waitUntilSuspended()
        let second = viewModel.startOpenSelection(for: publication) { _ in
            duplicateStarted = true
        }
        viewModel.cancelOpenSelection(for: LakeOfFireReader.Publication(title: "Different book"))
        await gate.release()
        await first.value
        await second?.value

        XCTAssertTrue(firstSelectionStayedCurrent)
        XCTAssertFalse(duplicateStarted)
    }

    @MainActor
    func testRefreshAndRepeatedTapShareOneOpenForSameSignedResource() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        let url = URL(string: "https://catalog.example/book?token=a%2Fb")!
        let original = LakeOfFireReader.Publication(title: "Book", downloadURL: url, downloadMediaType: "application/epub+zip")
        let refreshed = LakeOfFireReader.Publication(title: "Book", downloadURL: url, downloadMediaType: "application/epub+zip")
        XCTAssertNotEqual(original.id, refreshed.id)
        var opens = 0
        let first = try XCTUnwrap(viewModel.startOpenSelection(for: original) { selection in
            await gate.suspendIgnoringCancellation()
            XCTAssertTrue(viewModel.isCurrentOpenSelection(selection))
            opens += 1
        })
        await gate.waitUntilSuspended()
        viewModel.publicationFetcher = { _ in ([refreshed], nil) }
        await viewModel.fetchEditorsPicks().value
        let repeated = viewModel.startOpenSelection(for: refreshed) { _ in
            XCTFail("Repeated tap started another open")
        }
        await gate.release()
        await first.value
        await repeated?.value
        XCTAssertEqual(opens, 1)
        let next = viewModel.startOpenSelection(for: refreshed) { _ in opens += 1 }
        await next?.value
        XCTAssertEqual(opens, 2)
    }

    @MainActor
    func testRefreshRevokesOpenWhenResourceChangesOrDisappears() async throws {
        let original = LakeOfFireReader.Publication(title: "Book", downloadURL: URL(string: "https://catalog.example/book?token=a"))
        var rotated = original
        rotated.downloadURL = URL(string: "https://catalog.example/book?token=b")
        var retyped = original
        retyped.downloadMediaType = "application/epub+zip"
        var reattributed = original
        reattributed.author = "Another author"
        for refreshed in [[rotated], [retyped], [reattributed], []] {
            let viewModel = BookLibraryViewModel()
            let gate = BookOpenSelectionGate()
            let task = try XCTUnwrap(viewModel.startOpenSelection(for: original) { selection in
                await gate.suspendIgnoringCancellation()
                XCTAssertFalse(viewModel.isCurrentOpenSelection(selection))
            })
            await gate.waitUntilSuspended()
            viewModel.publicationFetcher = { _ in (refreshed, nil) }
            await viewModel.fetchEditorsPicks().value
            await gate.release()
            await task.value
            XCTAssertTrue(task.isCancelled)
        }
    }

    @MainActor
    func testProductionOpenPipelineRejectsCancellationIgnoringOlderSelection()
    async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let older = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in
                            await gate.suspendIgnoringCancellation()
                            events.append("older-import-complete")
                            return true
                        },
                        loadContent: {
                            events.append("older-load")
                            return true
                        },
                        navigate: { _ in events.append("older-navigate") },
                        publishNavigation: {
                            events.append("older-publish")
                        }
                    )
                )
            } catch {
                XCTFail("unexpected older open error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        let newer = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in true },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("newer-navigate")
                        },
                        publishNavigation: {
                            events.append("newer-publish")
                        }
                    )
                )
            } catch {
                XCTFail("unexpected newer open error: \(error)")
            }
        })
        await newer.value
        await gate.release()
        await older.value

        XCTAssertEqual(
            events,
            [
                "newer-navigate",
                "newer-publish",
                "older-import-complete",
            ]
        )
    }

    @MainActor
    func testCancelledEntrantDoesNotRevokeSuspendedHealthyProductionOpen()
    async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let healthy = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in
                            await gate.suspendIgnoringCancellation()
                            return true
                        },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("healthy-navigate")
                        },
                        publishNavigation: {
                            events.append("healthy-publish")
                        }
                    )
                )
            } catch {
                XCTFail("unexpected healthy open error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return viewModel.startOpenSelection { _ in
                events.append("cancelled")
            }
        }
        let cancelledResult = await cancelled.value
        XCTAssertNil(cancelledResult)
        XCTAssertTrue(events.isEmpty)

        await gate.release()
        await healthy.value

        XCTAssertEqual(events, ["healthy-navigate", "healthy-publish"])
    }

    @MainActor
    func testUnsupersededProductionOpenNavigatesAndPublishesExactlyOnce()
    async throws {
        let viewModel = BookLibraryViewModel()
        var events: [String] = []
        let task = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { false },
                        importContent: { existsLocally in
                            XCTAssertFalse(existsLocally)
                            return true
                        },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("navigate")
                        },
                        publishNavigation: { events.append("publish") }
                    )
                )
            } catch {
                XCTFail("unexpected open error: \(error)")
            }
        })

        await task.value

        XCTAssertEqual(events, ["navigate", "publish"])
    }

    @MainActor
    func testDisappearanceRevokesSuspendedProductionOpen() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let task = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in
                            await gate.suspendIgnoringCancellation()
                            return true
                        },
                        loadContent: { true },
                        navigate: { _ in events.append("navigate") },
                        publishNavigation: { events.append("publish") }
                    )
                )
            } catch {
                XCTFail("unexpected open error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        viewModel.cancelOpenSelection()
        await gate.release()
        await task.value

        XCTAssertTrue(events.isEmpty)
    }

    @MainActor
    func testDownloadedTopTapPipelineHonorsCancellationAfterSuspension()
    async throws {
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let task = Task { @MainActor in
            try await BookLibraryViewModel.openDownloaded(
                stages: .init(
                    resolveDownloadable: { true },
                    existsLocally: { true },
                    importContent: { _ in
                        await gate.suspendIgnoringCancellation()
                        return true
                    },
                    loadContent: {
                        events.append("load")
                        return true
                    },
                    navigate: { _ in events.append("navigate") },
                    publishNavigation: { events.append("publish") }
                )
            )
        }
        await gate.waitUntilSuspended()

        task.cancel()
        await gate.release()
        try await task.value

        XCTAssertTrue(events.isEmpty)
    }

    @MainActor
    func testDownloadedTopTapPipelinePublishesForCurrentOwner() async throws {
        var events: [String] = []
        try await BookLibraryViewModel.openDownloaded(
            stages: .init(
                resolveDownloadable: { true },
                existsLocally: { true },
                importContent: { existsLocally in
                    XCTAssertTrue(existsLocally)
                    return true
                },
                loadContent: { true },
                navigate: { claim in
                    XCTAssertTrue(claim.isCurrent())
                    events.append("navigate")
                },
                publishNavigation: { events.append("publish") }
            )
        )

        XCTAssertEqual(events, ["navigate", "publish"])
    }

    @MainActor
    func testSupersededOwnerCannotPublishAfterNavigatorReturns() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        var events: [String] = []
        let older = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in true },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("older-navigator-admitted")
                            await gate.suspendIgnoringCancellation()
                            XCTAssertFalse(claim.isCurrent())
                            events.append("older-navigator-returned")
                        },
                        publishNavigation: {
                            events.append("older-publish")
                        }
                    )
                )
            } catch {
                XCTFail("unexpected older navigation error: \(error)")
            }
        })
        await gate.waitUntilSuspended()

        let newer = try XCTUnwrap(viewModel.startOpenSelection { selection in
            do {
                try await viewModel.open(
                    selection: selection,
                    stages: .init(
                        resolveDownloadable: { true },
                        existsLocally: { true },
                        importContent: { _ in true },
                        loadContent: { true },
                        navigate: { claim in
                            XCTAssertTrue(claim.isCurrent())
                            events.append("newer-navigate")
                        },
                        publishNavigation: {
                            events.append("newer-publish")
                        }
                    )
                )
            } catch {
                XCTFail("unexpected newer navigation error: \(error)")
            }
        })
        await newer.value
        await gate.release()
        await older.value

        XCTAssertEqual(
            events,
            [
                "older-navigator-admitted",
                "newer-navigate",
                "newer-publish",
                "older-navigator-returned",
            ]
        )
    }
}

@MainActor
private final class BookCatalogLoadingFixture {
    let identifier = UUID().uuidString
    let session: URLSession
    var operations: [Task<Void, Never>] = []

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BookCatalogLoadingProtocol.self]
        // Longer than the stopLoading assertion: an ordinary transport timeout
        // must not masquerade as propagation of the caller's cancellation.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
    }

    func url(_ path: String) -> URL { URL(string: "https://catalog-loading.test/\(identifier)/\(path)")! }

    func set(_ reply: BookCatalogLoadingReplies.Reply, at url: URL) {
        BookCatalogLoadingProtocol.replies.set(reply, at: url)
    }

    var requests: [URL] { BookCatalogLoadingProtocol.replies.requests(for: identifier) }

    func close() async {
        operations.forEach { $0.cancel() }
        session.invalidateAndCancel()
        for operation in operations { await operation.value }
        BookCatalogLoadingProtocol.replies.remove(identifier: identifier)
    }
}

private final class BookCatalogLoadingReplies: @unchecked Sendable {
    enum Reply {
        case document(String, finalURL: URL? = nil, status: Int = 200)
        case held(started: XCTestExpectation, stopped: XCTestExpectation)
    }
    private let lock = NSLock()
    private var replies: [URL: Reply] = [:]
    private var recorded: [URL] = []

    func set(_ reply: Reply, at url: URL) {
        lock.lock()
        defer { lock.unlock() }
        replies[url] = reply
    }

    func take(at url: URL) -> Reply? {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(url)
        // Finite replies make a regressed cycle settle with an unexpected
        // request failure instead of spinning indefinitely in the test host.
        return replies.removeValue(forKey: url)
    }

    func requests(for identifier: String) -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.pathComponents.contains(identifier) }
    }

    func remove(identifier: String) {
        lock.lock()
        defer { lock.unlock() }
        replies = replies.filter { !$0.key.pathComponents.contains(identifier) }
        recorded.removeAll { $0.pathComponents.contains(identifier) }
    }
}

private final class BookCatalogLoadingProtocol: URLProtocol {
    static let replies = BookCatalogLoadingReplies()
    private let lock = NSLock()
    private var stopped: XCTestExpectation?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.replies.take(at: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        switch reply {
        case let .held(started, stopped):
            lock.lock()
            self.stopped = stopped
            lock.unlock()
            started.fulfill()
        case let .document(body, finalURL, status):
            let response = HTTPURLResponse(url: finalURL ?? url, statusCode: status,
                httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        lock.lock()
        let expectation = stopped
        stopped = nil
        lock.unlock()
        expectation?.fulfill()
    }
}

private extension URL {
    func appending(fragment: String) -> URL {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: true)!
        components.fragment = fragment
        return components.url!
    }
}
