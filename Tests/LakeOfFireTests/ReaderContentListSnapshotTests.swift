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

private actor ProgressCacheFetchProbe {
    var callsByURL: [URL: Int] = [:]
    var shouldFailNextForURL: URL?
    var gateURL: URL?
    private var gateWaiter: CheckedContinuation<Void, Never>?
    private var enteredGateContinuation: CheckedContinuation<Void, Never>?
    private var didEnterGate = false

    func setShouldFailNext(for url: URL?) { shouldFailNextForURL = url }
    func armGate(for url: URL) {
        gateURL = url
        didEnterGate = false
    }
    func waitUntilGateEntered() async {
        if didEnterGate { return }
        await withCheckedContinuation { enteredGateContinuation = $0 }
    }
    func releaseGate() {
        gateURL = nil
        gateWaiter?.resume()
        gateWaiter = nil
    }
    func fetch(_ url: URL) async throws -> ReaderContentCellProgressCache.Entry {
        let count = callsByURL[url, default: 0] + 1
        callsByURL[url] = count
        if gateURL == url {
            didEnterGate = true
            enteredGateContinuation?.resume()
            enteredGateContinuation = nil
            await withCheckedContinuation { gateWaiter = $0 }
        }
        if shouldFailNextForURL == url {
            shouldFailNextForURL = nil
            throw ProgressCacheTestError.transient
        }
        return ReaderContentCellProgressCache.Entry(
            readingProgress: Float(count) / 10.0,
            isFullArticleFinished: false,
            totalWordCount: 100,
            remainingTime: 60
        )
    }
    func callCount(for url: URL) -> Int { callsByURL[url, default: 0] }
}

private actor ProgressCacheCancellationProbe {
    var callsByURL: [URL: Int] = [:]
    var gateURL: URL?
    var ignoreCancellation = false
    private var gateWaiter: CheckedContinuation<Void, Never>?
    private var enteredGateContinuation: CheckedContinuation<Void, Never>?
    private var cancelledGateContinuation: CheckedContinuation<Void, Never>?
    private var finishedGateContinuation: CheckedContinuation<Void, Never>?
    private var didEnterGate = false
    private var didCancelGate = false
    private var didFinishGate = false

    func armGate(for url: URL, ignoreCancellation: Bool = false) {
        gateURL = url
        self.ignoreCancellation = ignoreCancellation
        didEnterGate = false
        didCancelGate = false
        didFinishGate = false
    }

    func waitUntilGateEntered() async {
        if didEnterGate { return }
        await withCheckedContinuation { enteredGateContinuation = $0 }
    }

    func waitUntilGateCancelled() async {
        if didCancelGate { return }
        await withCheckedContinuation { cancelledGateContinuation = $0 }
    }

    func waitUntilGateFinished() async {
        if didFinishGate { return }
        await withCheckedContinuation { finishedGateContinuation = $0 }
    }

    func releaseGate() {
        gateURL = nil
        gateWaiter?.resume()
        gateWaiter = nil
    }

    private func waitForGate() async {
        didEnterGate = true
        enteredGateContinuation?.resume()
        enteredGateContinuation = nil
        await withCheckedContinuation { gateWaiter = $0 }
    }

    private func handleGateCancelled() {
        didCancelGate = true
        cancelledGateContinuation?.resume()
        cancelledGateContinuation = nil
        if !ignoreCancellation {
            gateURL = nil
            gateWaiter?.resume()
            gateWaiter = nil
        }
    }

    func fetch(_ url: URL) async throws -> ReaderContentCellProgressCache.Entry {
        let count = callsByURL[url, default: 0] + 1
        callsByURL[url] = count
        let wasGated = gateURL == url
        if wasGated {
            gateURL = nil
            await withTaskCancellationHandler {
                await self.waitForGate()
            } onCancel: {
                Task {
                    await self.handleGateCancelled()
                }
            }
            if !ignoreCancellation {
                try Task.checkCancellation()
            }
            didFinishGate = true
            finishedGateContinuation?.resume()
            finishedGateContinuation = nil
        }
        return ReaderContentCellProgressCache.Entry(
            readingProgress: Float(count) / 10.0,
            isFullArticleFinished: false,
            totalWordCount: 100,
            remainingTime: 60
        )
    }

    func callCount(for url: URL) -> Int { callsByURL[url, default: 0] }
    func wasGateCancelled() -> Bool { didCancelGate }
}

private enum ProgressCacheTestError: Error {
    case transient
}

private final class ProgressCacheStorageKeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "store-a"
    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ next: String) {
        lock.lock()
        value = next
        lock.unlock()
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

    func testSelectionMatchesReaderURLRetainsCanonicalizedURLsAndRejectsInvalidated() throws {
        var config = Realm.Configuration()
        config.inMemoryIdentifier = UUID().uuidString
        config.objectTypes = [Bookmark.self]

        let realm = try Realm(configuration: config)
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

        XCTAssertEqual(
            viewModel.selectionMatchesReaderURL(
                articleID,
                readerPageURL: URL(string: "https://example.com/article#section-2")!
            ),
            true,
            "Fragment-canonicalized URLs that match via matchesReaderURL must retain selection"
        )
        XCTAssertEqual(
            viewModel.selectionMatchesReaderURL(
                articleID,
                readerPageURL: URL(string: "https://example.com/different")!
            ),
            false
        )
        XCTAssertNil(
            viewModel.selectionMatchesReaderURL(
                "missing-id",
                readerPageURL: URL(string: "https://example.com/article")!
            )
        )

        try realm.write {
            realm.delete(doomed)
        }
        XCTAssertEqual(
            viewModel.selectionMatchesReaderURL(
                doomedID,
                readerPageURL: URL(string: "https://example.com/doomed")!
            ),
            false
        )
    }

    func testProgressCacheEpochResetLRUAndInFlightFencing() async throws {
        let probe = ProgressCacheFetchProbe()
        let storageBox = ProgressCacheStorageKeyBox()
        let cache = ReaderContentCellProgressCache(
            maxEntries: 2,
            epochProvider: { revision in
                ReaderContentCellProgressCache.CacheEpoch(
                    revision: revision,
                    bookmarkConfigurationGeneration: 1,
                    storageKey: storageBox.get()
                )
            },
            fetcher: { url in
                try await probe.fetch(url)
            }
        )

        let urlA = URL(string: "https://example.com/a")!
        let urlB = URL(string: "https://example.com/b")!
        let urlC = URL(string: "https://example.com/c")!
        let urlD = URL(string: "https://example.com/d")!

        // 1. Same epoch caches results.
        let firstA = try await cache.load(url: urlA, revision: 1)
        let secondA = try await cache.load(url: urlA, revision: 1)
        XCTAssertEqual(firstA, secondA)
        let countA1 = await probe.callCount(for: urlA)
        XCTAssertEqual(countA1, 1)

        // 2. Concurrent loads for the same URL deduplicate to one fetch.
        await probe.armGate(for: urlB)
        async let concurrentB1 = cache.load(url: urlB, revision: 1)
        await probe.waitUntilGateEntered()
        async let concurrentB2 = cache.load(url: urlB, revision: 1)
        await Task.yield()
        await Task.yield()
        await probe.releaseGate()
        let (resB1, resB2) = try await (concurrentB1, concurrentB2)
        XCTAssertEqual(resB1, resB2)
        let countB1 = await probe.callCount(for: urlB)
        XCTAssertEqual(countB1, 1)

        // 3. LRU eviction keeps recently accessed urlA and evicts urlB when urlC arrives.
        _ = try await cache.load(url: urlA, revision: 1)
        _ = try await cache.load(url: urlC, revision: 1)
        _ = try await cache.load(url: urlA, revision: 1)
        let countAAfterLRU = await probe.callCount(for: urlA)
        XCTAssertEqual(countAAfterLRU, 1, "Recently used entry must survive LRU eviction")
        _ = try await cache.load(url: urlB, revision: 1)
        let countBAfterLRU = await probe.callCount(for: urlB)
        XCTAssertEqual(countBAfterLRU, 2, "Least recently used entry must have been evicted")

        // 4. Storage key change invalidates cached entries even with identical revision.
        storageBox.set("store-b")
        _ = try await cache.load(url: urlA, revision: 1)
        let countAAfterStorageChange = await probe.callCount(for: urlA)
        XCTAssertEqual(countAAfterStorageChange, 2)

        // 5. Revision 0 bypasses caching without resetting cached revision-1 entries.
        _ = try await cache.load(url: urlA, revision: 0)
        let countAAfterRevZero = await probe.callCount(for: urlA)
        XCTAssertEqual(countAAfterRevZero, 3)
        _ = try await cache.load(url: urlA, revision: 1)
        let countAAfterReturnToRev1 = await probe.callCount(for: urlA)
        XCTAssertEqual(countAAfterReturnToRev1, 3, "Revision 0 must not clear cached revision-1 entries")

        // 6. Failed fetch cleans up in-flight state so retry succeeds.
        await probe.setShouldFailNext(for: urlD)
        do {
            _ = try await cache.load(url: urlD, revision: 1)
            XCTFail("Expected transient fetch error")
        } catch is ProgressCacheTestError {
        }
        let recoveredD = try await cache.load(url: urlD, revision: 1)
        XCTAssertNotNil(recoveredD.readingProgress)
        let countD = await probe.callCount(for: urlD)
        XCTAssertEqual(countD, 2)
    }

    func testProgressCacheWaiterCancellationIsolationAndPostResetFencing() async throws {
        let probe = ProgressCacheCancellationProbe()
        let cache = ReaderContentCellProgressCache(
            maxEntries: 8,
            epochProvider: { revision in
                ReaderContentCellProgressCache.CacheEpoch(
                    revision: revision,
                    bookmarkConfigurationGeneration: 1,
                    storageKey: "store-cancel"
                )
            },
            fetcher: { url in
                try await probe.fetch(url)
            }
        )

        let urlA = URL(string: "https://example.com/waiter-isolation")!
        let urlB = URL(string: "https://example.com/all-waiters-cancel")!
        let urlC = URL(string: "https://example.com/reset-fence")!

        // 1. Cancelling waiter 1 wakes waiter 1 immediately without aborting waiter 2.
        await probe.armGate(for: urlA)
        let waiter1 = Task { try await cache.load(url: urlA, revision: 1) }
        await probe.waitUntilGateEntered()
        let waiter2 = Task { try await cache.load(url: urlA, revision: 1) }
        while await cache.inFlightWaiterCount(for: urlA) < 2 {
            await Task.yield()
        }
        waiter1.cancel()
        do {
            _ = try await waiter1.value
            XCTFail("Expected waiter 1 to throw CancellationError immediately")
        } catch is CancellationError {
        }
        let cancelledWhileWaiter2Active = await probe.wasGateCancelled()
        XCTAssertFalse(cancelledWhileWaiter2Active, "Cancelling one waiter must not cancel the shared fetch while another waiter remains")
        await probe.releaseGate()
        let entry2 = try await waiter2.value
        XCTAssertEqual(entry2.readingProgress, 0.1)
        let callsA = await probe.callCount(for: urlA)
        XCTAssertEqual(callsA, 1)

        // 2. Cancelling the only waiter cancels the shared fetch task and allows clean retry.
        await probe.armGate(for: urlB)
        let soleWaiter = Task { try await cache.load(url: urlB, revision: 1) }
        await probe.waitUntilGateEntered()
        soleWaiter.cancel()
        do {
            _ = try await soleWaiter.value
            XCTFail("Expected sole waiter to throw CancellationError")
        } catch is CancellationError {
        }
        await probe.waitUntilGateCancelled()
        let soleCancelled = await probe.wasGateCancelled()
        XCTAssertTrue(soleCancelled, "Cancelling the last waiter must cancel the shared fetch task")
        let retriedB = try await cache.load(url: urlB, revision: 1)
        XCTAssertEqual(retriedB.readingProgress, 0.2)
        let callsB = await probe.callCount(for: urlB)
        XCTAssertEqual(callsB, 2)

        // 3. A late-completing fetch from before resetCache() must still finish for its waiter
        // without poisoning a recreated same-revision epoch.
        await probe.armGate(for: urlC, ignoreCancellation: true)
        let staleWaiter = Task { try await cache.load(url: urlC, revision: 1) }
        await probe.waitUntilGateEntered()
        await cache.resetCache()
        await probe.releaseGate()
        let staleResult = try await staleWaiter.value
        XCTAssertEqual(staleResult.readingProgress, 0.1, "resetCache() must not fail in-flight waiters with CancellationError")
        await probe.waitUntilGateFinished()
        let freshC = try await cache.load(url: urlC, revision: 1)
        XCTAssertEqual(freshC.readingProgress, 0.2, "Late completion from a pre-reset generation must not poison the next epoch")
        let callsC = await probe.callCount(for: urlC)
        XCTAssertEqual(callsC, 2)
    }

    func testProgressCacheRevisionZeroStaleRevisionAndEpochAdvancePreserveActiveWaiters() async throws {
        let probe = ProgressCacheCancellationProbe()
        let cache = ReaderContentCellProgressCache(
            maxEntries: 8,
            epochProvider: { revision in
                ReaderContentCellProgressCache.CacheEpoch(
                    revision: revision,
                    bookmarkConfigurationGeneration: 1,
                    storageKey: "store-epoch-isolation"
                )
            },
            fetcher: { url in
                try await probe.fetch(url)
            }
        )

        let urlCached = URL(string: "https://example.com/cached")!
        let urlInFlight = URL(string: "https://example.com/in-flight")!
        let urlAdvancing = URL(string: "https://example.com/advancing")!
        let urlRev2Active = URL(string: "https://example.com/rev2-active")!

        // 1. Revision 0 bypasses cache directly without clearing revision 1 or cancelling active waiters.
        let cachedRev1 = try await cache.load(url: urlCached, revision: 1)
        XCTAssertEqual(cachedRev1.readingProgress, 0.1)
        await probe.armGate(for: urlInFlight)
        let rev1Waiter = Task { try await cache.load(url: urlInFlight, revision: 1) }
        await probe.waitUntilGateEntered()

        let rev0Result = try await cache.load(url: urlCached, revision: 0)
        XCTAssertEqual(rev0Result.readingProgress, 0.2)
        let cachedAfterRev0 = try await cache.load(url: urlCached, revision: 1)
        XCTAssertEqual(cachedAfterRev0.readingProgress, 0.1, "Revision 0 must not clear newer cached entries")
        let cachedCallsAfterRev0 = await probe.callCount(for: urlCached)
        XCTAssertEqual(cachedCallsAfterRev0, 2)
        let cancelledByRev0 = await probe.wasGateCancelled()
        XCTAssertFalse(cancelledByRev0, "Revision 0 must not cancel in-flight waiters")

        await probe.releaseGate()
        let rev1WaiterResult = try await rev1Waiter.value
        XCTAssertEqual(rev1WaiterResult.readingProgress, 0.1)

        // 2. Advancing to revision 2 lets prior revision-1 in-flight waiters finish without poisoning revision 2's cache.
        await probe.armGate(for: urlAdvancing)
        let priorEpochWaiter = Task { try await cache.load(url: urlAdvancing, revision: 1) }
        await probe.waitUntilGateEntered()

        let rev2Result = try await cache.load(url: urlAdvancing, revision: 2)
        XCTAssertEqual(rev2Result.readingProgress, 0.2)
        let cancelledByEpochAdvance = await probe.wasGateCancelled()
        XCTAssertFalse(cancelledByEpochAdvance, "Advancing epoch must not cancel prior-epoch waiters")

        await probe.releaseGate()
        let priorEpochResult = try await priorEpochWaiter.value
        XCTAssertEqual(priorEpochResult.readingProgress, 0.1, "Prior-epoch waiter must receive its fetched entry")
        await probe.waitUntilGateFinished()

        let rev2CachedAfterLatePrior = try await cache.load(url: urlAdvancing, revision: 2)
        XCTAssertEqual(rev2CachedAfterLatePrior.readingProgress, 0.2, "Late prior-epoch completion must not overwrite newer epoch cache")
        let advancingCalls = await probe.callCount(for: urlAdvancing)
        XCTAssertEqual(advancingCalls, 2)

        // 3. Lower revision for the same (bookmarkConfigurationGeneration, storageKey) bypasses directly
        // without regressing currentEpoch, clearing revision 2 entries, or cancelling active revision 2 waiters.
        await probe.armGate(for: urlRev2Active)
        let rev2ActiveWaiter = Task { try await cache.load(url: urlRev2Active, revision: 2) }
        await probe.waitUntilGateEntered()

        let staleLowerRev = try await cache.load(url: urlAdvancing, revision: 1)
        XCTAssertEqual(staleLowerRev.readingProgress, 0.3)
        let cancelledByLowerRev = await probe.wasGateCancelled()
        XCTAssertFalse(cancelledByLowerRev, "Stale lower revision must not cancel newer-epoch waiters")
        let rev2StillCached = try await cache.load(url: urlAdvancing, revision: 2)
        XCTAssertEqual(rev2StillCached.readingProgress, 0.2, "Stale lower revision must not regress currentEpoch or clear newer cache")
        let advancingCallsAfterLowerRev = await probe.callCount(for: urlAdvancing)
        XCTAssertEqual(advancingCallsAfterLowerRev, 3)

        await probe.releaseGate()
        let rev2ActiveResult = try await rev2ActiveWaiter.value
        XCTAssertEqual(rev2ActiveResult.readingProgress, 0.1)
        let rev2ActiveCached = try await cache.load(url: urlRev2Active, revision: 2)
        XCTAssertEqual(rev2ActiveCached.readingProgress, 0.1)
        let rev2ActiveCalls = await probe.callCount(for: urlRev2Active)
        XCTAssertEqual(rev2ActiveCalls, 1)
    }

    func testBookCoverPixelSizeCacheInvalidatesOnFileOverwrite() async throws {
        BookCoverImageView.resetCoverPixelSizeCacheForTesting()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookCoverPixelSizeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appendingPathComponent("cover.png")
        try writeTestPNG(width: 12, height: 24, to: coverURL)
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
            "Overwritten cover image at the same URL must not return stale cached pixel dimensions"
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
