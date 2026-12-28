import Combine
import CoreGraphics
import Foundation
import ImageIO
import RealmSwift
import XCTest
import SwiftUI
@testable import LakeOfFireContent
@testable import LakeOfFireReader

@objc(LakeOfFireTestsDeleteCommandContent)
private final class DeleteCommandContent: Bookmark, DeletableReaderContent {
    var deleteCalls = 0
    var deletion: (@MainActor () async throws -> Void)?
    var deleteActionTitle: String { "Delete" }

    override class func shouldIncludeInDefaultSchema() -> Bool { false }

    @MainActor
    func delete() async throws {
        deleteCalls += 1
        try await deletion?()
    }
}

@MainActor
final class ReaderContentListSnapshotTests: XCTestCase {
    func testDeleteConfirmationCancelPerformsZeroDeletes() throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        presentation.dismiss()
        XCTAssertNil(presentation.confirm?())
        XCTAssertEqual(item.deleteCalls, 0)
        XCTAssertNil(model.deleteDialog)
    }

    func testDeleteConfirmationCommandDeletesExactlyOnce() async throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        let command = try XCTUnwrap(presentation.confirm?())
        XCTAssertNil(presentation.confirm?())
        await command.value
        XCTAssertEqual(item.deleteCalls, 1)
        XCTAssertNil(model.deleteDialog)
    }

    func testDeleteConfirmationCommandRetainsError() async throws {
        let item = DeleteCommandContent()
        item.deletion = { throw ReaderFileDeleteError.blockedCloudOnly }
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        let command = try XCTUnwrap(presentation.confirm?())
        await command.value
        XCTAssertEqual(item.deleteCalls, 1)
        guard case .error? = model.deleteDialog else {
            return XCTFail("The command error must remain available to the alert presenter")
        }
    }

    func testOlderDeleteCompletionDoesNotClearNewerConfirmation() async throws {
        try await checkOlderDeletePreservesNewerConfirmation(sameItem: false, fails: false)
    }

    func testConfirmedCommandRetainsErrorAfterAlertBindingDismissal() async throws {
        let item = DeleteCommandContent()
        item.deletion = { throw ReaderFileDeleteError.blockedCloudOnly }
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let binding = model.deleteDialogBinding(isActive: .constant(true))
        let presentation = try XCTUnwrap(binding.wrappedValue)
        // SwiftUI dismisses the alert through its binding when a button is
        // tapped; this is not a new user request or an explicit cancellation.
        binding.wrappedValue = nil
        let command = try XCTUnwrap(presentation.confirm?())
        presentation.dismiss()
        await command.value
        XCTAssertEqual(item.deleteCalls, 1)
        guard case .error? = model.deleteDialog else {
            return XCTFail("Alert dismissal must not suppress the confirmed command's error")
        }
    }

    func testOlderDeleteCompletionDoesNotClearNewerSameItemConfirmation() async throws {
        try await checkOlderDeletePreservesNewerConfirmation(sameItem: true, fails: false)
    }

    func testOlderDeleteErrorDoesNotReplaceNewerConfirmation() async throws {
        try await checkOlderDeletePreservesNewerConfirmation(sameItem: false, fails: true)
    }

    func testOlderDeleteErrorDoesNotReplaceNewerSameItemConfirmation() async throws {
        try await checkOlderDeletePreservesNewerConfirmation(sameItem: true, fails: true)
    }

    private func checkOlderDeletePreservesNewerConfirmation(sameItem: Bool, fails: Bool) async throws {
        let oldItem = DeleteCommandContent()
        oldItem.compoundKey = "old"
        let newItem = sameItem ? oldItem : DeleteCommandContent()
        if !sameItem { newItem.compoundKey = "new" }
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [oldItem])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        defer { oldItem.deletion = nil }
        oldItem.deletion = {
            // Resume only after the replacement request is installed; this
            // does not depend on a delay or a particular Task.yield schedule.
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    model.presentDeleteConfirmation(for: [newItem])
                    continuation.resume()
                }
            }
            if fails { throw ReaderFileDeleteError.blockedCloudOnly }
        }
        let command = try XCTUnwrap(presentation.confirm?())
        await command.value
        XCTAssertEqual(oldItem.deleteCalls, 1)
        XCTAssertEqual(newItem.deleteCalls, sameItem ? 1 : 0)
        XCTAssertNotEqual(model.deleteDialogGeneration, presentation.id)
        guard case .confirm(let items, _, _, _)? = model.deleteDialog else {
            return XCTFail("An older completion must preserve the newer confirmation")
        }
        XCTAssertEqual(items.map(\.compoundKey), [newItem.compoundKey])
    }

    func testConfirmedCommandCapturedBeforeTaskStartsPreservesNewerRequest() async throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        let command = try XCTUnwrap(presentation.confirm?())
        model.presentDeleteConfirmation(for: [item])
        let newerGeneration = model.deleteDialogGeneration
        await command.value
        XCTAssertEqual(item.deleteCalls, 1, "Presentation fencing must not revoke confirmed deletion")
        XCTAssertEqual(model.deleteDialogGeneration, newerGeneration)
        guard case .confirm? = model.deleteDialog else {
            return XCTFail("The request made before task entry must remain presented")
        }
    }

    func testRetiredSameItemAlertCannotClearOrConfirmNewPresentation() async throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let oldBinding = model.deleteDialogBinding(isActive: .constant(true))
        let oldPresentation = try XCTUnwrap(oldBinding.wrappedValue)

        model.presentDeleteConfirmation(for: [item])
        let newBinding = model.deleteDialogBinding(isActive: .constant(true))
        let newPresentation = try XCTUnwrap(newBinding.wrappedValue)
        XCTAssertNotEqual(oldPresentation.id, newPresentation.id)

        oldBinding.wrappedValue = nil
        oldPresentation.dismiss()
        XCTAssertNil(oldPresentation.confirm?())
        XCTAssertEqual(newBinding.wrappedValue?.id, newPresentation.id)
        XCTAssertEqual(item.deleteCalls, 0)

        let command = try XCTUnwrap(newPresentation.confirm?())
        await command.value
        XCTAssertEqual(item.deleteCalls, 1)
    }

    func testCustomDeleteRetiresOldPromptAndCannotReplaceNewerConfirmation() async throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let oldBinding = model.deleteDialogBinding(isActive: .constant(true))
        let oldPresentation = try XCTUnwrap(oldBinding.wrappedValue)

        let command = try XCTUnwrap(model.requestDeleteOperation {
            model.presentDeleteConfirmation(for: [item])
            throw ReaderFileDeleteError.blockedCloudOnly
        })
        XCTAssertNil(model.deleteDialog)
        XCTAssertNil(oldPresentation.confirm?())

        await command.value
        guard case .confirm? = model.deleteDialog else {
            return XCTFail("The more recent confirmation must remain presented")
        }
        XCTAssertEqual(item.deleteCalls, 0)
    }

    func testCurrentCustomDeleteReportsFailure() async throws {
        let model = ReaderContentListModalsModel()
        let command = try XCTUnwrap(model.requestDeleteOperation {
            throw ReaderFileDeleteError.blockedCloudOnly
        })
        await command.value
        guard case .error? = model.deleteDialog else {
            return XCTFail("The current custom deletion failure must remain presented")
        }
    }

    func testCancelledDeleteDoesNotPublishFailure() async throws {
        let item = DeleteCommandContent()
        item.deletion = { throw CancellationError() }
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let presentation = try XCTUnwrap(model.deleteDialogBinding(isActive: .constant(true)).wrappedValue)
        let command = try XCTUnwrap(presentation.confirm?())
        await command.value
        XCTAssertNil(model.deleteDialog)
    }

    func testCancelledCallerCannotAdmitDeletionOrRetireConfirmation() async throws {
        let item = DeleteCommandContent()
        let model = ReaderContentListModalsModel()
        model.presentDeleteConfirmation(for: [item])
        let binding = model.deleteDialogBinding(isActive: .constant(true))
        let presentation = try XCTUnwrap(binding.wrappedValue)

        let cancelledCaller = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertNil(presentation.confirm?())
            XCTAssertNil(model.requestDeleteOperation {
                XCTFail("A cancelled caller must not start deletion")
            })
        }
        await cancelledCaller.value
        XCTAssertEqual(binding.wrappedValue?.id, presentation.id)
        XCTAssertEqual(item.deleteCalls, 0)

        let command = try XCTUnwrap(presentation.confirm?())
        await command.value
        XCTAssertEqual(item.deleteCalls, 1)
    }

    func testFilteredContentsAndIDsPublishAsOneAlignedSnapshot() async throws {
        let first = contentFile(path: "first.epub")
        let second = contentFile(path: "second.epub")
        let viewModel = ReaderContentListViewModel(
            initialContents: [first]
        )
        var observedCounts = [(contents: Int, ids: Int)]()
        let observation = viewModel.objectWillChange.sink {
            observedCounts.append(
                (
                    contents: viewModel.filteredContents.count,
                    ids: viewModel.filteredContentIDs.count
                )
            )
        }
        defer { observation.cancel() }

        try await viewModel.load(contents: [first, second])

        XCTAssertFalse(observedCounts.isEmpty)
        XCTAssertTrue(
            observedCounts.allSatisfy { $0.contents == $0.ids },
            "Every observable list state must pair values with the same number of stable IDs"
        )
        XCTAssertEqual(viewModel.filteredContents.count, 2)
        XCTAssertEqual(viewModel.filteredContentIDs.count, 2)
    }

    func testUnmanagedContentLimitKeepsValuesAndIDsAligned() async throws {
        let contents = (0...10_000).map { contentFile(path: "book-\($0).epub") }
        let viewModel = ReaderContentListViewModel<ContentFile>()

        try await viewModel.load(contents: contents, sortOrder: .providedOrder)

        XCTAssertEqual(viewModel.filteredContents.count, 10_000)
        XCTAssertEqual(viewModel.filteredContentIDs.count, 10_000)
        XCTAssertEqual(
            viewModel.filteredContents.map(\.compoundKey),
            viewModel.filteredContentIDs
        )
    }

    func testDeleteBlockedByStatusMatchesFileEligibility() {
        for blockedStatus in [CloudDriveSyncStatus.cloudOnly, .downloading, .loadingStatus] {
            XCTAssertTrue(
                isReaderContentDeleteBlocked(contentIsFile: true, status: blockedStatus),
                "ContentFile delete must be blocked while status is \(blockedStatus)"
            )
            XCTAssertFalse(
                isReaderContentDeleteBlocked(contentIsFile: false, status: blockedStatus),
                "Non-file content delete must not be blocked by cloud file status \(blockedStatus)"
            )
        }
        for allowedStatus in [CloudDriveSyncStatus.localOnly, .availableLocally, .uploading, .fileMissing] {
            XCTAssertFalse(
                isReaderContentDeleteBlocked(contentIsFile: true, status: allowedStatus),
                "ContentFile delete must stay enabled while status is \(allowedStatus)"
            )
        }
    }

    func testHasIdenticalLiveBackingChecksLiveRealmIdentityFrozenAndInvalidatedStates() throws {
        var configA = Realm.Configuration()
        configA.inMemoryIdentifier = UUID().uuidString
        configA.objectTypes = [ContentFile.self]

        var configB = Realm.Configuration()
        configB.inMemoryIdentifier = UUID().uuidString
        configB.objectTypes = [ContentFile.self]

        let realmA = try Realm(configuration: configA)
        let realmB = try Realm(configuration: configB)

        let fileA1 = contentFile(path: "shared.epub")
        let fileA2 = contentFile(path: "other.epub")
        let fileB1 = contentFile(path: "shared.epub")

        try realmA.write {
            realmA.add([fileA1, fileA2])
        }
        try realmB.write {
            realmB.add(fileB1)
        }

        let fileA1Alias = try XCTUnwrap(
            realmA.object(ofType: ContentFile.self, forPrimaryKey: fileA1.compoundKey)
        )
        let frozenA1 = fileA1.freeze()

        XCTAssertTrue(ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA1], [fileA1]))
        XCTAssertTrue(ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA1], [fileA1Alias]))
        XCTAssertFalse(
            ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA1], [fileA2]),
            "Distinct managed rows in the same live Realm must not match"
        )
        XCTAssertFalse(
            ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA1], [fileB1]),
            "Same compoundKey across different Realms must not match"
        )
        XCTAssertFalse(
            ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA1], [frozenA1]),
            "Live and frozen instances must not match"
        )
        XCTAssertFalse(
            ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([frozenA1], [frozenA1]),
            "Frozen instances do not have live backing"
        )

        try realmA.write {
            realmA.delete(fileA2)
        }
        XCTAssertTrue(fileA2.isInvalidated)
        XCTAssertFalse(
            ReaderContentListViewModel<ContentFile>.hasIdenticalLiveBacking([fileA2], [fileA2]),
            "Invalidated Realm objects must never match"
        )
    }

    func testViewModelFiltersInvalidatedManagedObjectsOnInitAndLoad() async throws {
        var config = Realm.Configuration()
        config.inMemoryIdentifier = UUID().uuidString
        config.objectTypes = [ContentFile.self]

        let realm = try await Realm(configuration: config, actor: MainActor.shared)
        let kept = contentFile(path: "kept.epub")
        let deleted = contentFile(path: "deleted.epub")
        try realm.write {
            realm.add([kept, deleted])
        }
        try realm.write {
            realm.delete(deleted)
        }
        XCTAssertTrue(deleted.isInvalidated)

        let viewModel = ReaderContentListViewModel(
            initialContents: [kept, deleted],
            sortOrder: .publicationDate,
            hasLoadedBefore: true
        )
        XCTAssertEqual(viewModel.filteredContentIDs, [kept.compoundKey])
        XCTAssertEqual(viewModel.filteredContents.count, 1)

        try await viewModel.load(contents: [deleted, kept], sortOrder: .providedOrder)
        XCTAssertEqual(viewModel.filteredContentIDs, [kept.compoundKey])
        XCTAssertEqual(viewModel.filteredContents.count, 1)

        try await viewModel.load(contents: [deleted, kept], sortOrder: .title)
        XCTAssertEqual(viewModel.filteredContentIDs, [kept.compoundKey])
        XCTAssertEqual(viewModel.filteredContents.count, 1)
    }

    func testSelectionRefreshRetainsCanonicalizedURLsAndClearsMissingRows() async throws {
        var config = Realm.Configuration()
        config.inMemoryIdentifier = UUID().uuidString
        config.objectTypes = [Bookmark.self]

        let realm = try await Realm(configuration: config, actor: MainActor.shared)
        let article = Bookmark()
        article.url = URL(string: "https://example.com/article")!
        article.updateCompoundKey()
        let doomed = Bookmark()
        doomed.url = URL(string: "https://example.com/doomed")!
        doomed.updateCompoundKey()
        try realm.write {
            realm.add([article, doomed])
        }

        let viewModel = ReaderContentListViewModel(initialContents: [article, doomed], hasLoadedBefore: true)
        let articleID = article.compoundKey
        let doomedID = doomed.compoundKey
        var selection: String? = articleID
        let generation = UUID()
        let selectionBinding = Binding<String?>(
            get: { selection },
            set: { selection = $0 }
        )

        XCTAssertNil(
            ReaderContentSelectionDispatch.refresh(
                contents: viewModel.filteredContents,
                readerPageURL: URL(string: "https://example.com/article#section-2")!,
                isReaderProvisionallyNavigating: false,
                selectedKey: articleID,
                capturedGeneration: generation,
                selection: selectionBinding,
                currentGeneration: { generation }
            ),
            "Fragment-canonicalized URLs that match via matchesReaderURL must retain selection"
        )
        XCTAssertEqual(selection, articleID)

        let mismatchedSelection = try XCTUnwrap(
            ReaderContentSelectionDispatch.refresh(
                contents: viewModel.filteredContents,
                readerPageURL: URL(string: "https://example.com/different")!,
                isReaderProvisionallyNavigating: false,
                selectedKey: articleID,
                capturedGeneration: generation,
                selection: selectionBinding,
                currentGeneration: { generation }
            )
        )
        try await mismatchedSelection.value
        XCTAssertNil(selection, "A URL mismatch clears the active row selection")

        selection = "missing-id"
        let missingSelection = try XCTUnwrap(
            ReaderContentSelectionDispatch.refresh(
                contents: viewModel.filteredContents,
                readerPageURL: URL(string: "https://example.com/article")!,
                isReaderProvisionallyNavigating: false,
                selectedKey: "missing-id",
                capturedGeneration: generation,
                selection: selectionBinding,
                currentGeneration: { generation }
            )
        )
        try await missingSelection.value
        XCTAssertNil(selection, "A selection for a missing row is cleared")

        selection = doomedID
        try realm.write {
            realm.delete(doomed)
        }
        let invalidatedSelection = try XCTUnwrap(
            ReaderContentSelectionDispatch.refresh(
                contents: viewModel.filteredContents + [doomed],
                readerPageURL: URL(string: "https://example.com/doomed")!,
                isReaderProvisionallyNavigating: false,
                selectedKey: doomedID,
                capturedGeneration: generation,
                selection: selectionBinding,
                currentGeneration: { generation }
            )
        )
        try await invalidatedSelection.value
        XCTAssertNil(selection, "An invalidated row selection is cleared")
    }

    func testBookCoverPixelSizeReadsSamePathFileOverwrite() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookCoverPixelSizeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appendingPathComponent("cover.png")
        try writeTestPNG(width: 12, height: 24, to: coverURL)
        let cover = BookCoverImageView(imageURL: coverURL, dimension: 100)
        let firstSize = await BookCoverImageView.cachedImagePixelSize(for: coverURL)
        XCTAssertEqual(firstSize, CGSize(width: 12, height: 24))

        // Overwrite the exact same file path with different dimensions and mtime.
        try writeTestPNG(width: 48, height: 16, to: coverURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: coverURL.path
        )
        let updatedSize = await BookCoverImageView.cachedImagePixelSize(for: coverURL)
        XCTAssertEqual(
            updatedSize,
            CGSize(width: 48, height: 16),
            "The current image must be read after the file at the same URL is overwritten"
        )
    }

    private func writeTestPNG(width: Int, height: Int, to url: URL) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage(),
           let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw XCTSkip("Unable to create test PNG")
        }
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func contentFile(path: String) -> ContentFile {
        let file = ContentFile()
        file.url = URL(string: "ebook://book/\(path)")!
        file.updateCompoundKey()
        return file
    }
}
