import XCTest
import SwiftUIDownloads
import SwiftUIWebView
@testable import LakeOfFireContent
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
            try FileManager.default.moveItem(at: download.url, to: download.url.appendingPathExtension("offline"))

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
    func testRefreshAndRepeatedTapShareOneOpenForSameSignedResource() async throws {
        let viewModel = BookLibraryViewModel()
        let gate = BookOpenSelectionGate()
        let url = URL(string: "https://catalog.example/book?token=a%2Fb")!
        let original = Publication(title: "Book", downloadURL: url, downloadMediaType: "application/epub+zip")
        let refreshed = Publication(title: "Book", downloadURL: url, downloadMediaType: "application/epub+zip")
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
        let original = Publication(title: "Book", downloadURL: URL(string: "https://catalog.example/book?token=a"))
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
