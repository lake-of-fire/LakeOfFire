import LakeOfFireWeb
import LakeOfFireFiles
import SwiftUI
import LakeOfFireContent
import LakeOfFireCore
import Foundation
import Darwin
import RealmSwift
import RealmSwiftGaps
import LakeKit
import ImageIO
import Combine
import CoreText

struct ReaderNewBadge: View {
    @Environment(\.controlSize) private var controlSize
    @ScaledMetric(relativeTo: .caption2) private var compactFontSize: CGFloat = 10

    public var body: some View {
        Text("NEW")
            .font(isCompactControlSize ? .system(size: compactFontSize, weight: .semibold) : .caption2)
            .fontWeight(.semibold)
            .textCase(.uppercase)
            .foregroundStyle(.white)
            .padding(.horizontal, isCompactControlSize ? 5 : 6)
            .padding(.vertical, isCompactControlSize ? 2 : 3)
            .modifier {
                if #available(iOS 16, macOS 14, *) {
                    $0.baselineOffset(-0.5)
                } else { $0 }
            }
            .background(
                Capsule().fill(
                    Color(
                        red: 0x1d / 255.0,
                        green: 0x46 / 255.0,
                        blue: 0x75 / 255.0
                    )
                )
            )
    }

    private var isCompactControlSize: Bool {
        switch controlSize {
        case .mini, .small:
            return true
        default:
            return false
        }
    }
}

private let ebookAbsoluteDateFormatter: DateFormatter = {
    ReaderDateFormatter.makeAbsoluteFormatter(dateStyle: .medium)
}()

@globalActor
fileprivate actor ReaderContentCellActor {
    static var shared = ReaderContentCellActor()
}

/// Caches per-URL reading progress and metadata for the active upstream
/// `readingProgressRevision`, deduplicating concurrent in-flight loads and
/// skipping the secondary metadata Realm read whenever progress is absent or 0.
actor ReaderContentCellProgressCache {
    static let shared = ReaderContentCellProgressCache()

    struct Entry: Sendable, Equatable {
        let readingProgress: Float?
        let isFullArticleFinished: Bool?
        let totalWordCount: Int?
        let remainingTime: TimeInterval?
    }

    struct CacheEpoch: Hashable, Sendable {
        let revision: UInt64
        let bookmarkConfigurationGeneration: UInt64
        let storageKey: String
    }

    private struct InFlightKey: Hashable, Sendable {
        let url: URL
        let generation: UInt64
        let epoch: CacheEpoch
    }

    private struct CachedEntry {
        let entry: Entry
        var lastAccessTick: UInt64
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Entry, Error>]
    }

    private let maxEntries: Int
    private let epochProvider: @Sendable (UInt64) -> CacheEpoch
    private let fetcher: @Sendable (URL) async throws -> Entry

    private var currentEpoch: CacheEpoch?
    private var cacheGeneration: UInt64 = 0
    private var entries: [URL: CachedEntry] = [:]
    private var inFlight: [InFlightKey: InFlightEntry] = [:]
    private var accessTick: UInt64 = 0

    init(
        maxEntries: Int = 512,
        epochProvider: @escaping @Sendable (UInt64) -> CacheEpoch = { revision in
            let bookmarkConfigGeneration = ReaderContentLoader.bookmarkRealmConfigurationGeneration
            let storageKey = RealmBackgroundActor.shared.realmCacheKey(
                for: ReaderContentLoader.bookmarkRealmConfiguration
            )
            return CacheEpoch(
                revision: revision,
                bookmarkConfigurationGeneration: bookmarkConfigGeneration,
                storageKey: storageKey
            )
        },
        fetcher: @escaping @Sendable (URL) async throws -> Entry = { url in
            try await ReaderContentCellProgressCache.fetchFresh(url: url)
        }
    ) {
        self.maxEntries = max(1, maxEntries)
        self.epochProvider = epochProvider
        self.fetcher = fetcher
    }

    func inFlightWaiterCount(for url: URL) -> Int {
        inFlight.reduce(0) { partial, item in
            item.key.url == url ? partial + item.value.waiters.count : partial
        }
    }

    private func advanceEpoch(to epoch: CacheEpoch) {
        cacheGeneration &+= 1
        currentEpoch = epoch
        entries.removeAll(keepingCapacity: true)
        accessTick = 0
    }

    func resetCache() {
        cacheGeneration &+= 1
        currentEpoch = nil
        entries.removeAll(keepingCapacity: true)
        accessTick = 0
    }

    private func evictLeastRecentlyUsedIfNeeded(beforeInserting url: URL) {
        guard entries[url] == nil, entries.count >= maxEntries else { return }
        if let oldestKey = entries.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick })?.key {
            entries.removeValue(forKey: oldestKey)
        }
    }

    private func completeInFlight(
        key: InFlightKey,
        entryID: UUID,
        result: Result<Entry, Error>
    ) {
        guard let pending = inFlight[key],
              pending.id == entryID else {
            return
        }
        inFlight.removeValue(forKey: key)
        switch result {
        case .success(let entry):
            if cacheGeneration == key.generation, currentEpoch == key.epoch {
                evictLeastRecentlyUsedIfNeeded(beforeInserting: key.url)
                accessTick &+= 1
                entries[key.url] = CachedEntry(entry: entry, lastAccessTick: accessTick)
            }
            for continuation in pending.waiters.values {
                continuation.resume(returning: entry)
            }
        case .failure(let error):
            for continuation in pending.waiters.values {
                continuation.resume(throwing: error)
            }
        }
    }

    private func cancelWaiter(
        key: InFlightKey,
        waiterID: UUID
    ) {
        guard var pending = inFlight[key],
              let continuation = pending.waiters.removeValue(forKey: waiterID) else {
            return
        }
        if pending.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            pending.task.cancel()
        } else {
            inFlight[key] = pending
        }
        continuation.resume(throwing: CancellationError())
    }

    private func awaitInFlight(
        key: InFlightKey,
        waiterID: UUID
    ) async throws -> Entry {
        try Task.checkCancellation()
        let isCurrentEpoch = cacheGeneration == key.generation && currentEpoch == key.epoch
        if isCurrentEpoch, var cached = entries[key.url] {
            accessTick &+= 1
            cached.lastAccessTick = accessTick
            entries[key.url] = cached
            return cached.entry
        }
        if inFlight[key] == nil {
            guard isCurrentEpoch else {
                return try await fetcher(key.url)
            }
            let newID = UUID()
            let fetcher = self.fetcher
            let created = Task {
                let result: Result<Entry, Error>
                do {
                    result = .success(try await fetcher(key.url))
                } catch {
                    result = .failure(error)
                }
                await self.completeInFlight(
                    key: key,
                    entryID: newID,
                    result: result
                )
            }
            inFlight[key] = InFlightEntry(id: newID, task: created, waiters: [:])
        }
        return try await withCheckedThrowingContinuation { continuation in
            if var pending = inFlight[key] {
                pending.waiters[waiterID] = continuation
                inFlight[key] = pending
            } else {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func load(url: URL, revision: UInt64) async throws -> Entry {
        try Task.checkCancellation()
        guard revision > 0 else {
            return try await fetcher(url)
        }
        let epoch = epochProvider(revision)
        if let existingEpoch = currentEpoch {
            if existingEpoch != epoch {
                if existingEpoch.bookmarkConfigurationGeneration == epoch.bookmarkConfigurationGeneration,
                   existingEpoch.storageKey == epoch.storageKey,
                   epoch.revision < existingEpoch.revision {
                    return try await fetcher(url)
                }
                advanceEpoch(to: epoch)
            }
        } else {
            advanceEpoch(to: epoch)
        }
        if var cached = entries[url] {
            accessTick &+= 1
            cached.lastAccessTick = accessTick
            entries[url] = cached
            return cached.entry
        }
        let key = InFlightKey(url: url, generation: cacheGeneration, epoch: epoch)
        let waiterID = UUID()
        let entry = try await withTaskCancellationHandler {
            try await self.awaitInFlight(
                key: key,
                waiterID: waiterID
            )
        } onCancel: {
            Task {
                await self.cancelWaiter(
                    key: key,
                    waiterID: waiterID
                )
            }
        }
        try Task.checkCancellation()
        return entry
    }

    private static func fetchFresh(url: URL) async throws -> Entry {
        let progressResult = try await ReaderContentReadingProgressLoader.readingProgressLoader?(url)
        try Task.checkCancellation()
        // `ReaderContentCellBody` only displays `remainingTime` when
        // `readingProgress > 0` (`isProgressVisible`) and never displays
        // `totalWordCount`. Skipping `readingProgressMetadataLoader` when
        // progress is absent or zero avoids a redundant Realm open, freeze,
        // and `EffectiveReadProvider` computation on every unread/unstarted cell.
        let metadataResult: ReaderContentProgressMetadata?
        if let progress = progressResult?.0, progress > 0 {
            metadataResult = try await ReaderContentReadingProgressLoader.readingProgressMetadataLoader?(url)
        } else {
            metadataResult = nil
        }
        return Entry(
            readingProgress: progressResult?.0,
            isFullArticleFinished: progressResult?.1,
            totalWordCount: metadataResult?.totalWordCount,
            remainingTime: metadataResult?.remainingTime
        )
    }
}

fileprivate struct ReaderContentCellDisplayState: Equatable {
    var readingProgress: Float?
    var isFullArticleFinished: Bool?
    var title = ""
    var author: String?
    var humanReadablePublicationDate: String?
    var imageURL: URL?
    var sourceIconURL: URL?
    var sourceTitle: String?
    var totalWordCount: Int?
    var remainingTime: TimeInterval?
    var hasLoadedDisplayState = false
}

enum ReaderContentCellHistoryState: Equatable, Sendable {
    case loading
    case unread
    case read
}

/// Same-row metadata edits must restart the one generation-fenced loader.
/// Progress stored in other models needs a separate upstream invalidation signal.
struct ReaderContentCellLoadIdentity: Hashable {
    let compoundKey: String
    let includesSource: Bool
    let url: URL
    let modifiedAt: Date
    let imageURL: URL?
    let readingProgressRevision: UInt64

    init(item: any ReaderContentProtocol, includesSource: Bool, readingProgressRevision: UInt64 = 0) {
        compoundKey = item.compoundKey
        self.includesSource = includesSource
        url = item.url
        modifiedAt = item.modifiedAt
        imageURL = item.imageUrl
        self.readingProgressRevision = readingProgressRevision
    }
}

/// A retained cell also reloads when its original physical row is replaced.
/// Realm row keys are scoped to their store, and unmanaged objects have no row.
struct ReaderContentCellDisplayLoadIdentity: Hashable {
    let revision: ReaderContentCellLoadIdentity
    let physicalRowID: UInt64?
    let realmFileURL: URL?
    let inMemoryIdentifier: String?

    init?(item: any ReaderContentProtocol, includesSource: Bool, readingProgressRevision: UInt64 = 0) {
        guard !item.isInvalidated else { return nil }
        revision = .init(item: item, includesSource: includesSource, readingProgressRevision: readingProgressRevision)
        let configuration = item.realm?.configuration
        physicalRowID = configuration == nil ? nil : item.id
        realmFileURL = configuration?.fileURL
        inMemoryIdentifier = configuration?.inMemoryIdentifier
    }
}

private struct ReaderContentCellReadingProgressRevisionKey: EnvironmentKey {
    static let defaultValue: UInt64 = 0
}

public extension EnvironmentValues {
    /// The host observes its reading models once; retained rows only restart
    /// their metadata load, preserving row, history and annotation ownership.
    var readerContentCellReadingProgressRevision: UInt64 {
        get { self[ReaderContentCellReadingProgressRevisionKey.self] }
        set { self[ReaderContentCellReadingProgressRevisionKey.self] = newValue }
    }
}

private func usableReaderContentSourceIconURL(_ url: URL?) -> URL? {
    guard let url, !url.isNativeReaderView else { return nil }
    return url
}

private let openedHistoryURLCacheQueue = DispatchQueue(label: "OpenedHistoryURLCacheQueue")

/// Shared unfiltered `HistoryRecord` observer projecting canonical opened URLs.
/// Replaces per-cell filtered Realm observers so scrolling lists share one
/// Realm subscription with downstream per-URL coalescing and account-switch
/// resubscription.
@MainActor
final class OpenedHistoryURLCache {
    static let shared = OpenedHistoryURLCache()

    private let projectionCache: RealmCollectionProjectionCache<HistoryRecord, Set<String>>

    init() {
        projectionCache = RealmCollectionProjectionCache(
            queue: openedHistoryURLCacheQueue,
            debounceInterval: .seconds(0.15),
            configurationProvider: { ReaderContentLoader.historyRealmConfiguration },
            projectSnapshot: { realm in
                var canonicalURLs = Set<String>()
                for record in realm.objects(HistoryRecord.self).where({ !$0.isDeleted }) {
                    canonicalURLs.insert(HistoryRecord.canonicalHistoryURL(for: record.url).absoluteString)
                }
                return canonicalURLs
            },
            onError: { error in
                debugPrint("Failed to observe opened history URLs", error)
            }
        )
    }

    func ensureObservingCurrentConfiguration() {
        projectionCache.ensureObservingCurrentConfiguration()
    }

    func currentHistoryState(for itemURL: URL) -> ReaderContentCellHistoryState {
        ensureObservingCurrentConfiguration()
        let canonicalKey = HistoryRecord.canonicalHistoryURL(for: itemURL).absoluteString
        switch projectionCache.stateSubject.value {
        case .idle, .loading:
            return .loading
        case .failed:
            return .unread
        case let .loaded(_, canonicalURLs):
            return canonicalURLs.contains(canonicalKey) ? .read : .unread
        }
    }

    func historyStatePublisher(for itemURL: URL) -> AnyPublisher<ReaderContentCellHistoryState, Never> {
        ensureObservingCurrentConfiguration()
        let canonicalKey = HistoryRecord.canonicalHistoryURL(for: itemURL).absoluteString
        return projectionCache.stateSubject
            .map { state -> ReaderContentCellHistoryState in
                switch state {
                case .idle, .loading:
                    return .loading
                case .failed:
                    return .unread
                case let .loaded(_, canonicalURLs):
                    return canonicalURLs.contains(canonicalKey) ? .read : .unread
                }
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

private struct ReaderContentCellDisplayOwner: Equatable, Sendable {
    let storageScope: String
    let compoundKey: String
    let physicalRowID: UInt64
    let url: URL

    func matches(_ item: any ReaderContentProtocol) -> Bool {
        !item.isInvalidated && !item.isDeleted
            && item.id == physicalRowID && item.compoundKey == compoundKey && item.url == url
    }
}

@MainActor
class ReaderContentCellViewModel<C: ReaderContentProtocol & ObjectKeyIdentifiable>: ObservableObject {
    private struct MetadataSignature: Equatable {
        let owner: ReaderContentCellDisplayOwner
        let modifiedAt: Date
        let imageURL: URL?
        let includeSource: Bool
        let tracksReadingProgress: Bool
    }

    @Published var forceShowBookmark = false
    @Published private var displayState = ReaderContentCellDisplayState()
    @Published private(set) var historyState = ReaderContentCellHistoryState.loading
    private var loadGeneration: UInt64 = 0
    private var displayedOwner: ReaderContentCellDisplayOwner?
    private var loadedMetadataSignature: MetadataSignature?
    private var loadedReadingProgressRevision: UInt64?

    var readingProgress: Float? { displayState.readingProgress }
    var isFullArticleFinished: Bool? { displayState.isFullArticleFinished }
    var hasLoadedHistoryState: Bool { historyState != .loading }
    var title: String { displayState.title }
    var author: String? { displayState.author }
    var humanReadablePublicationDate: String? { displayState.humanReadablePublicationDate }
    var imageURL: URL? { displayState.imageURL }
    var sourceIconURL: URL? { displayState.sourceIconURL }
    var sourceTitle: String? { displayState.sourceTitle }
    var totalWordCount: Int? { displayState.totalWordCount }
    var remainingTime: TimeInterval? { displayState.remainingTime }
    var hasLoadedDisplayState: Bool { displayState.hasLoadedDisplayState }

    private let imageURLLoader: @MainActor (C) async throws -> URL?
    private let readingProgressLoader: (@Sendable (URL) async throws -> (Float, Bool)?)?

    init(
        imageURLLoader: @escaping @MainActor (C) async throws -> URL? = {
            try await $0.imageURLToDisplay()
        },
        readingProgressLoader: (@Sendable (URL) async throws -> (Float, Bool)?)? = nil
    ) {
        self.imageURLLoader = imageURLLoader
        self.readingProgressLoader = readingProgressLoader
    }

    func observeHistory(
        for itemURL: URL,
        cache: OpenedHistoryURLCache = .shared
    ) async throws {
        try Task.checkCancellation()
        let initialState = cache.currentHistoryState(for: itemURL)
        if historyState != initialState {
            historyState = initialState
        }

        let historyStatePublisher = cache.historyStatePublisher(for: itemURL)
        let historyStates = AsyncStream<ReaderContentCellHistoryState> { continuation in
            let cancellable = historyStatePublisher.sink { state in
                continuation.yield(state)
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
            }
        }

        for await nextState in historyStates {
            try Task.checkCancellation()
            guard historyState != nextState else { continue }
            historyState = nextState
        }
        try Task.checkCancellation()
    }

    @MainActor
    func load(item: C, includeSource: Bool, readingProgressRevision: UInt64 = 0) async throws {
        try Task.checkCancellation()
        loadGeneration &+= 1
        let generation = loadGeneration
        guard !item.isInvalidated, !item.isDeleted,
              let reference = ReaderContentLoader.ContentReference(content: item) else { return }
        let config = reference.realmConfiguration
        let storage = reference.storageAdmission
        let owner = ReaderContentCellDisplayOwner(
            storageScope: storage.scopeIdentity, compoundKey: reference.contentKey, physicalRowID: item.id, url: item.url
        )
        let signature = MetadataSignature(
            owner: owner,
            modifiedAt: item.modifiedAt,
            imageURL: item.imageUrl,
            includeSource: includeSource,
            tracksReadingProgress: item.tracksReadingProgress
        )
        let validateStorage: @Sendable () throws -> Void = {
            guard storage.matchesCurrentStorageIdentity({
                RealmBackgroundActor.shared.realmCacheKey(for: config)
            }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
        }
        let readingProgressLoader = self.readingProgressLoader

        // When only `readingProgressRevision` changed for the same row metadata,
        // refresh progress without re-running `imageURLLoader` or reopening the
        // metadata Realm.
        if loadedMetadataSignature == signature,
           loadedReadingProgressRevision != readingProgressRevision,
           displayState.hasLoadedDisplayState {
            let progress: ReaderContentCellProgressCache.Entry?
            if signature.tracksReadingProgress {
                if let readingProgressLoader {
                    let result = try await readingProgressLoader(owner.url)
                    try Task.checkCancellation()
                    guard generation == loadGeneration else { throw CancellationError() }
                    try validateStorage()
                    let metadata = try await ReaderContentReadingProgressLoader.readingProgressMetadataLoader?(owner.url)
                    progress = ReaderContentCellProgressCache.Entry(
                        readingProgress: result?.0,
                        isFullArticleFinished: result?.1,
                        totalWordCount: metadata?.totalWordCount,
                        remainingTime: metadata?.remainingTime
                    )
                } else {
                    progress = try await ReaderContentCellProgressCache.shared.load(
                        url: owner.url, revision: readingProgressRevision
                    )
                }
            } else {
                progress = nil
            }
            try Task.checkCancellation()
            guard generation == loadGeneration else { throw CancellationError() }
            let currentItem = try await reference.resolveOnMainActor() as? C
            try Task.checkCancellation()
            guard generation == loadGeneration, let currentItem, owner.matches(currentItem) else {
                throw CancellationError()
            }
            try reference.validateStorage()
            var nextDisplayState = displayState
            nextDisplayState.readingProgress = progress?.readingProgress
            nextDisplayState.isFullArticleFinished = progress?.isFullArticleFinished
            nextDisplayState.totalWordCount = progress?.totalWordCount
            nextDisplayState.remainingTime = progress?.remainingTime
            loadedReadingProgressRevision = readingProgressRevision
            if displayState != nextDisplayState {
                displayState = nextDisplayState
            }
            return
        }

        if let displayedOwner, displayedOwner != owner {
            self.displayedOwner = nil
            loadedMetadataSignature = nil
            loadedReadingProgressRevision = nil
            displayState = ReaderContentCellDisplayState()
        } else if displayState.hasLoadedDisplayState {
            var nextState = displayState
            nextState.hasLoadedDisplayState = false
            displayState = nextState
        }
        let imageURL = try await imageURLLoader(item)
        try Task.checkCancellation()
        guard generation == loadGeneration, owner.matches(item) else { throw CancellationError() }
        try reference.validateStorage()
        let nextDisplayState = try await { @ReaderContentCellActor in
            try await RealmBackgroundActor.shared.prepareStorage(for: config, storageAdmission: storage)
            try Task.checkCancellation()
            try validateStorage()
            let realm = try await RealmWriteExecutionProtection.openRealm(configuration: config, actor: ReaderContentCellActor.shared)
            try Task.checkCancellation()
            try validateStorage()
            guard let item = realm.object(ofType: C.self, forPrimaryKey: owner.compoundKey),
                  owner.matches(item) else {
                throw CancellationError()
            }

            let resolvedTitle = ReaderContentLoader.resolvedDisplayTitle(
                item.title,
                needsClipboardIndicator: item.needsClipboardIndicator
            )
            let trimmedTitle = resolvedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = trimmedTitle.isEmpty ? "Untitled" : trimmedTitle
            let author = item.author.trimmingCharacters(in: .whitespacesAndNewlines)
            let shouldDisplayPublicationDate = item.displayPublicationDate || item.isPhysicalMedia
            let humanReadablePublicationDate = shouldDisplayPublicationDate ? item.humanReadablePublicationDate : nil
            let itemSourceIconURL = item.sourceIconURL
            let feed = (item as? FeedEntry)?.getFeed()
            let feedTitle = feed?.title
            let sourceIconURL = usableReaderContentSourceIconURL(feed?.iconUrl) ?? usableReaderContentSourceIconURL(itemSourceIconURL)
            @ReaderContentCellActor func validateProgressOwner() async throws {
                await realm.asyncRefresh()
                try Task.checkCancellation()
                try validateStorage()
                guard owner.matches(item) else { throw CancellationError() }
            }
            var progress: ReaderContentCellProgressCache.Entry?
            if item.tracksReadingProgress {
                if let readingProgressLoader {
                    let result = try await readingProgressLoader(owner.url)
                    try await validateProgressOwner()
                    let metadata = try await ReaderContentReadingProgressLoader.readingProgressMetadataLoader?(owner.url)
                    progress = ReaderContentCellProgressCache.Entry(
                        readingProgress: result?.0,
                        isFullArticleFinished: result?.1,
                        totalWordCount: metadata?.totalWordCount,
                        remainingTime: metadata?.remainingTime
                    )
                } else {
                    progress = try await ReaderContentCellProgressCache.shared.load(
                        url: owner.url, revision: readingProgressRevision
                    )
                }
                try await validateProgressOwner()
            }

            var sourceTitle: String?
            if includeSource {
                if owner.url.isSnippetURL {
                    sourceTitle = "Snippet"
                } else if let feedTitle {
                    sourceTitle = feedTitle
                } else if let host = owner.url.host, !host.isEmpty {
                    sourceTitle = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                }
            }

            return ReaderContentCellDisplayState(
                readingProgress: progress?.readingProgress,
                isFullArticleFinished: progress?.isFullArticleFinished,
                title: title,
                author: author.isEmpty ? nil : author,
                humanReadablePublicationDate: humanReadablePublicationDate,
                imageURL: imageURL,
                sourceIconURL: sourceIconURL,
                sourceTitle: sourceTitle,
                totalWordCount: progress?.totalWordCount,
                remainingTime: progress?.remainingTime,
                hasLoadedDisplayState: true
            )
        }()
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        // The view can supply a frozen Realm object, which remains readable
        // even after the live row is retired. Reopen its captured store.
        let currentItem = try await reference.resolveOnMainActor() as? C
        try Task.checkCancellation()
        guard generation == loadGeneration, let currentItem, owner.matches(currentItem) else {
            throw CancellationError()
        }
        try reference.validateStorage()
        displayedOwner = owner
        loadedMetadataSignature = signature
        loadedReadingProgressRevision = readingProgressRevision
        if displayState != nextDisplayState {
            displayState = nextDisplayState
        }
    }

}

public struct ReaderContentCellAppearance {
    public var maxCellHeight: CGFloat
    public var alwaysShowThumbnails: Bool
    public var isEbookStyle: Bool
    public var includeSource: Bool
    public var showsNewBadge: Bool
    public var thumbnailDimension: CGFloat?
    public var thumbnailCornerRadius: CGFloat?

    public init(
        maxCellHeight: CGFloat,
        alwaysShowThumbnails: Bool = true,
        isEbookStyle: Bool = false,
        includeSource: Bool = false,
        showsNewBadge: Bool = true,
        thumbnailDimension: CGFloat? = nil,
        thumbnailCornerRadius: CGFloat? = nil
    ) {
        self.maxCellHeight = maxCellHeight
        self.alwaysShowThumbnails = alwaysShowThumbnails
        self.isEbookStyle = isEbookStyle
        self.includeSource = includeSource
        self.showsNewBadge = showsNewBadge
        self.thumbnailDimension = thumbnailDimension
        self.thumbnailCornerRadius = thumbnailCornerRadius
    }
}

public enum ReaderContentCellStyle: Sendable {
    case card
    case plain
}

private struct ReaderContentCellStyleKey: EnvironmentKey {
    static let defaultValue: ReaderContentCellStyle = .plain
}

public extension EnvironmentValues {
    var readerContentCellStyle: ReaderContentCellStyle {
        get { self[ReaderContentCellStyleKey.self] }
        set { self[ReaderContentCellStyleKey.self] = newValue }
    }
}

public extension View {
    func readerContentCellStyle(_ style: ReaderContentCellStyle) -> some View {
        environment(\.readerContentCellStyle, style)
    }
}

public struct ReaderContentCellAnnotationStatus: Equatable, Sendable {
    public var noteCount: Int
    public var unfinishedTaskCount: Int
    public var finishedTaskCount: Int

    public init(noteCount: Int = 0, unfinishedTaskCount: Int = 0, finishedTaskCount: Int = 0) {
        self.noteCount = noteCount
        self.unfinishedTaskCount = unfinishedTaskCount
        self.finishedTaskCount = finishedTaskCount
    }

    public var taskSymbolName: String? {
        if unfinishedTaskCount > 0 {
            return "circle"
        }
        if finishedTaskCount > 0 {
            return "checkmark.circle"
        }
        return nil
    }
}

private struct ReaderContentCellAnnotationStatusLoaderKey: EnvironmentKey {
    static let defaultValue: @MainActor (URL, String) async -> ReaderContentCellAnnotationStatus = { _, _ in
        ReaderContentCellAnnotationStatus()
    }
}

public extension EnvironmentValues {
    var readerContentCellAnnotationStatusLoader: @MainActor (URL, String) async -> ReaderContentCellAnnotationStatus {
        get { self[ReaderContentCellAnnotationStatusLoaderKey.self] }
        set { self[ReaderContentCellAnnotationStatusLoaderKey.self] = newValue }
    }
}

public extension View {
    func readerContentCellAnnotationStatusLoader(
        _ loader: @escaping @MainActor (URL, String) async -> ReaderContentCellAnnotationStatus
    ) -> some View {
        environment(\.readerContentCellAnnotationStatusLoader, loader)
    }
}

private struct ReaderContentNewBadgeEligibleIDsKey: EnvironmentKey {
    static let defaultValue: Set<String>? = nil
}

public extension View {
    func readerContentNewBadgeEligibleIDs(_ ids: Set<String>) -> some View {
        environment(\.readerContentNewBadgeEligibleIDs, ids)
    }
}

private extension EnvironmentValues {
    var readerContentNewBadgeEligibleIDs: Set<String>? {
        get { self[ReaderContentNewBadgeEligibleIDsKey.self] }
        set { self[ReaderContentNewBadgeEligibleIDsKey.self] = newValue }
    }
}

extension ReaderContentProtocol {
    @ViewBuilder public func readerContentCellView(
        appearance: ReaderContentCellAppearance,
        customLeadingMenuOptions: ((Self) -> AnyView)? = nil,
        customMenuOptions: ((Self) -> AnyView)?
    ) -> some View {
        ReaderContentCell(
            item: self,
            appearance: appearance,
            customLeadingMenuOptions: customLeadingMenuOptions,
            customMenuOptions: customMenuOptions
        )
    }

    @ViewBuilder public func readerContentCellView(
        appearance: ReaderContentCellAppearance
    ) -> some View {
        readerContentCellView(
            appearance: appearance,
            customMenuOptions: nil
        )
    }

    @ViewBuilder public func readerContentCellView(
        maxCellHeight: CGFloat,
        alwaysShowThumbnails: Bool = true,
        isEbookStyle: Bool = false,
        includeSource: Bool = false,
        showsNewBadge: Bool = true,
        thumbnailDimension: CGFloat? = nil,
        thumbnailCornerRadius: CGFloat? = nil
    ) -> some View {
        readerContentCellView(
            appearance: ReaderContentCellAppearance(
                maxCellHeight: maxCellHeight,
                alwaysShowThumbnails: alwaysShowThumbnails,
                isEbookStyle: isEbookStyle,
                includeSource: includeSource,
                showsNewBadge: showsNewBadge,
                thumbnailDimension: thumbnailDimension,
                thumbnailCornerRadius: thumbnailCornerRadius
            )
        )
    }
}

struct CloudDriveSyncStatusView: View {
    @ObservedRealmObject var item: ContentFile

    @EnvironmentObject var cloudDriveSyncStatusModel: CloudDriveSyncStatusModel

    private var title: String? {
        switch cloudDriveSyncStatusModel.status {
        case .fileMissing:
            return "File Missing"
        case .localOnly:
            return "Local File"
        case .cloudOnly:
            return "In iCloud"
        case .downloading:
            return "Downloading from iCloud"
        case .uploading:
            return "Uploading to iCloud"
        case .availableLocally:
            return "Available Offline"
        case .loadingStatus:
            return nil
        }
    }

    private var systemImage: String? {
        switch cloudDriveSyncStatusModel.status {
        case .fileMissing:
            return "exclamationmark.icloud"
        case .localOnly:
            return "icloud.slash"
        case .cloudOnly:
            return "icloud"
        case .downloading:
            return "icloud.and.arrow.down"
        case .uploading:
            return "icloud.and.arrow.up"
        case .availableLocally:
            return "checkmark.icloud"
        case .loadingStatus:
            return nil
        }
    }

    var body: some View {
        if let title, let systemImage {
            Label(title, systemImage: systemImage)
        } else {
            Text("").hidden()
        }
    }
}

public struct ReaderContentBookCoverRenderedWidthPreferenceKey: PreferenceKey {
    public static var defaultValue: CGFloat = 0

    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

public struct ReaderContentCell<C: ReaderContentProtocol & ObjectKeyIdentifiable>: View {
    @ObservedRealmObject private var item: C
    private let appearance: ReaderContentCellAppearance
    private let customLeadingMenuOptions: ((C) -> AnyView)?
    private let customMenuOptions: ((C) -> AnyView)?

    public init(
        item: C,
        appearance: ReaderContentCellAppearance,
        customLeadingMenuOptions: ((C) -> AnyView)? = nil,
        customMenuOptions: ((C) -> AnyView)? = nil
    ) {
        self._item = ObservedRealmObject(wrappedValue: item)
        self.appearance = appearance
        self.customLeadingMenuOptions = customLeadingMenuOptions
        self.customMenuOptions = customMenuOptions
    }

    public init(
        item: C,
        maxCellHeight: CGFloat,
        alwaysShowThumbnails: Bool = true,
        isEbookStyle: Bool = false,
        includeSource: Bool = false,
        thumbnailDimension: CGFloat? = nil,
        thumbnailCornerRadius: CGFloat? = nil
    ) {
        self.init(
            item: item,
            appearance: ReaderContentCellAppearance(
                maxCellHeight: maxCellHeight,
                alwaysShowThumbnails: alwaysShowThumbnails,
                isEbookStyle: isEbookStyle,
                includeSource: includeSource,
                thumbnailDimension: thumbnailDimension,
                thumbnailCornerRadius: thumbnailCornerRadius
            )
        )
    }

    public var body: some View {
        ReaderContentCellBody(
            item: item,
            appearance: appearance,
            customLeadingMenuOptions: customLeadingMenuOptions,
            customMenuOptions: customMenuOptions
        )
    }
}

/// Keeps `@EnvironmentObject ReaderContentListModalsModel` isolated inside the
/// lazily evaluated `Menu` so scrolling cells never subscribe to modal state.
private struct ReaderContentCellDeleteMenuButton: View {
    let deletable: any DeletableReaderContent
    @EnvironmentObject private var readerContentListModalsModel: ReaderContentListModalsModel

    var body: some View {
        Button(role: .destructive) {
            readerContentListModalsModel.presentDeleteConfirmation(for: [deletable])
        } label: {
            Label(deletable.deleteActionTitle, systemImage: "trash")
        }
    }
}

/// Keeps Realm observation at the cell boundary so nested builders use one resolved object.
private struct ReaderContentCellBody<C: ReaderContentProtocol & ObjectKeyIdentifiable>: View {
    let item: C
    var appearance: ReaderContentCellAppearance
    var customLeadingMenuOptions: ((C) -> AnyView)? = nil
    var customMenuOptions: ((C) -> AnyView)? = nil

    static var buttonSize: CGFloat { 26 }

    @Environment(\.readerContentCellStyle) private var readerContentCellStyle
    @Environment(\.readerContentCellReadingProgressRevision) private var readingProgressRevision
    @Environment(\.readerContentCellAnnotationStatusLoader) private var readerContentCellAnnotationStatusLoader
    @Environment(\.readerContentCellAnnotationStatusUpdates) private var readerContentCellAnnotationStatusUpdates
    @Environment(\.readerContentNewBadgeEligibleIDs) private var readerContentNewBadgeEligibleIDs
    @Environment(\.stackListGroupBoxContentInsets) private var stackListGroupBoxContentInsets
    @Environment(\.controlSize) private var controlSize
#if DEBUG
    @Environment(\.readerContentVideoMakerOpenAction) private var readerContentVideoMakerOpenAction
#endif

    @ScaledMetric(relativeTo: .caption) private var sourceIconSize = 14
    @ScaledMetric(relativeTo: .caption2) private var scaledSmallNewBadgeHeight: CGFloat = 15
    @StateObject private var viewModel = ReaderContentCellViewModel<C>()
    @State private var annotationStatus = ReaderContentCellAnnotationStatus()

    init(
        item: C,
        appearance: ReaderContentCellAppearance,
        customLeadingMenuOptions: ((C) -> AnyView)? = nil,
        customMenuOptions: ((C) -> AnyView)? = nil
    ) {
        self.item = item
        self.appearance = appearance
        self.customLeadingMenuOptions = customLeadingMenuOptions
        self.customMenuOptions = customMenuOptions
    }

    private var buttonSize: CGFloat { Self.buttonSize }

    private var thumbnailEdgeLength: CGFloat {
        max(1, appearance.thumbnailDimension ?? appearance.maxCellHeight)
    }

    private var effectiveCardCellHeight: CGFloat {
        appearance.maxCellHeight
    }

    private var usesCompactControlSize: Bool {
        controlSize == .small || controlSize == .mini
    }

    private var compactScale: CGFloat {
        0.4
    }

    private var compactCellHeight: CGFloat {
        max(1, appearance.maxCellHeight * compactScale)
    }

    private var compactCellMinWidth: CGFloat {
        appearance.maxCellHeight + 30
    }

    private var compactThumbnailEdgeLength: CGFloat {
        max(1, thumbnailEdgeLength * compactScale)
    }

    private var displayImageURL: URL? {
        if let imageURL = viewModel.imageURL { return imageURL }
        if let feed = item as? FeedEntry { return feed.storedImageURLToDisplay }
        return item.imageUrl
    }

    private var resolvedSourceIconURL: URL? {
        usableReaderContentSourceIconURL(viewModel.sourceIconURL) ?? usableReaderContentSourceIconURL(item.sourceIconURL)
    }

    private var usesSourceIconAsThumbnail: Bool {
        displayImageURL == nil && resolvedSourceIconURL != nil
    }

    private var inlineSourceIconURL: URL? {
        usesSourceIconAsThumbnail ? nil : resolvedSourceIconURL
    }

    private var displaySourceTitle: String? {
        if let title = viewModel.sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        guard appearance.includeSource else { return nil }
        if item.url.isSnippetURL {
            return "Snippet"
        }
        if item.url.contentKind != .webpage {
            return item.url.contentKindTitle
        }
        if let host = item.url.host, !host.isEmpty {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return nil
    }

    private var displayAuthor: String? {
        if let author = viewModel.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            return author
        }
        let fallback = item.author.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    private var fallbackTitle: String {
        let primary = viewModel.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty {
            return primary
        }

        let normalizedTitle = ReaderContentLoader.normalizedDisplayTitle(
            item.title,
            needsClipboardIndicator: item.needsClipboardIndicator
        )
        let fallback = normalizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallback.isEmpty {
            return fallback
        }

        if item.url.isSnippetURL {
            return "Untitled"
        }

        if item.url.contentKind != .webpage {
            return item.url.contentKindTitle
        }

        if let host = item.url.host, !host.isEmpty {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }

        return item.url.absoluteString
    }

    private var comparisonTitles: [String] {
        [viewModel.title, fallbackTitle]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func isSameAsAnyTitle(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return comparisonTitles.contains(normalized)
    }

    private var bookAuthorText: String? {
        guard let author = displayAuthor, !isSameAsAnyTitle(author) else { return nil }
        return author
    }

    private var displayTitle: String {
        fallbackTitle
    }

    private var showsUnreadIndicator: Bool {
        viewModel.historyState == .unread
    }

    private var isProgressVisible: Bool {
        if let readingProgressFloat = viewModel.readingProgress, readingProgressFloat > 0 {
            return true
        }
        return false
    }

    private var remainingDurationText: String? {
        Self.formatMetadata(remainingTime: viewModel.remainingTime)
    }

    private static func formatMetadata(remainingTime: TimeInterval?) -> String? {
        guard let remainingTime, remainingTime > 1,
              let formatted = ReaderDateFormatter.shortDurationString(from: remainingTime) else {
            return nil
        }
        return "\(formatted) left"
    }

    private var publicationDateText: String? {
        if let formatted = viewModel.humanReadablePublicationDate, !formatted.isEmpty {
            return formatted
        }
        if item.displayPublicationDate || item.isPhysicalMedia {
            if let fallback = item.humanReadablePublicationDate?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
                return fallback
            }
        }
        if appearance.isEbookStyle {
            if let fallback = item.humanReadablePublicationDate?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
                return fallback
            }
            if let date = item.publicationDate {
                return ReaderDateFormatter.absoluteString(from: date, dateFormatter: ebookAbsoluteDateFormatter)
            }
        }
        return nil
    }

    private var titleLineLimit: Int {
        if appearance.maxCellHeight >= 110 {
            return 3
        }
        return 1
    }

    private var thumbnailCornerRadius: CGFloat {
        if let custom = appearance.thumbnailCornerRadius {
            return custom
        }

        let containerCornerRadius = stackListCornerRadius
        let insetOffset = min(stackListGroupBoxContentInsets.leading, stackListGroupBoxContentInsets.top)
        let baseCornerRadius = max(0, containerCornerRadius - insetOffset)
        let scale = min(thumbnailEdgeLength / max(appearance.maxCellHeight, 1), 1)
        let scaledCornerRadius = baseCornerRadius * scale
        let upperBound = min(containerCornerRadius, thumbnailEdgeLength / 2)

        return max(0, min(upperBound, scaledCornerRadius))
    }

    private var contentColumnHeight: CGFloat? {
        if appearance.thumbnailDimension != nil || hasVisibleThumbnail {
            return readerContentCellStyle == .card ? effectiveCardCellHeight : appearance.maxCellHeight
        }
        return nil
    }

    private enum ThumbnailChoice {
        case image(URL)
        case icon(URL)
        case initial(String)
        case symbol(String)
    }

    private var fallbackInitial: String {
        guard let first = displayTitle.first else { return "#" }
        return String(first).uppercased()
    }

    private var thumbnailChoice: ThumbnailChoice? {
        if let imageURL = displayImageURL {
            return .image(imageURL)
        }
        if let iconURL = resolvedSourceIconURL {
            return .icon(iconURL)
        }
        guard appearance.alwaysShowThumbnails else { return nil }
        if item.needsClipboardIndicator {
            return .symbol("paperclip")
        }
        return .initial(fallbackInitial)
    }

    private var hasVisibleThumbnail: Bool {
        thumbnailChoice != nil
    }

    private var usesPlainLayout: Bool {
        readerContentCellStyle == .plain
    }

    private var metadataRowVerticalOffset: CGFloat {
        guard readerContentCellStyle == .card else { return 0 }
        return 4
    }

    private var bottomAccessoryVerticalOffset: CGFloat {
        guard readerContentCellStyle == .card else { return 0 }
        return metadataRowVerticalOffset + 1
    }

    private var bottomBlockVerticalOffset: CGFloat {
        0
    }

    private var bottomBlockSpacing: CGFloat {
        isProgressVisible ? -4 : 0
    }

    private var showsAudioBadge: Bool {
        item.hasAudio
    }

#if DEBUG
    @ViewBuilder
    private var videoMakerMenuItem: some View {
        if let readerContentVideoMakerOpenAction, item.hasTranscriptTracerVideoSource {
            Button {
                readerContentVideoMakerOpenAction([item])
            } label: {
                Label("Make Video", systemImage: "film")
            }
        }
    }
#endif

    @ViewBuilder
    private var sourceOrAuthorRow: some View {
        if appearance.isEbookStyle, let author = bookAuthorText {
            Text(author)
                .lineLimit(1)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if appearance.includeSource, let sourceTitle = displaySourceTitle {
            HStack(spacing: 6) {
                if let sourceIconURL = inlineSourceIconURL {
                    ReaderContentSourceIconImage(sourceIconURL: sourceIconURL, iconSize: sourceIconSize)
                }
                Text(sourceTitle)
                    .lineLimit(1)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static var notesBadgeSymbolName: String {
        if #available(iOS 26, macOS 26, *) {
            return "text.pad.header"
        }
        return "note.text"
    }

    @ViewBuilder
    private var topStatusRow: some View {
        HStack(spacing: 8) {
            if showsNewBadge {
                ReaderNewBadge()
                    .controlSize(.small)
                    .transition(.opacity.animation(.default))
            }

            if showsAudioBadge {
                Image(systemName: "headphones")
                    .imageScale(.small)
                    .transition(.opacity.animation(.default))
            }

            if !usesCompactControlSize, annotationStatus.noteCount > 0 {
                Image(systemName: Self.notesBadgeSymbolName)
                    .imageScale(.small)
            }

            if !usesCompactControlSize, let taskSymbolName = annotationStatus.taskSymbolName {
                Image(systemName: taskSymbolName)
                    .imageScale(.small)
            }

            if let item = item as? ContentFile {
                CloudDriveSyncStatusView(item: item)
                    .labelStyle(.iconOnly)
                    .font(.callout)
                    .imageScale(.small)
            }
        }
        .foregroundStyle(.secondary)
        .frame(height: scaledSmallNewBadgeHeight)
    }

    @ViewBuilder
    private var publicationDateRow: some View {
        if let publicationDate = publicationDateText {
            Text(publicationDate)
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.9)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .layoutPriority(2)
        }
    }

    @ViewBuilder
    private var progressMetadata: some View {
        if let readingProgressFloat = viewModel.readingProgress, isProgressVisible {
            HStack(spacing: 8) {
                ProgressView(value: min(1, readingProgressFloat))
                    .tint((viewModel.isFullArticleFinished ?? false) ? Color("Green") : .secondary)
                    .frame(width: 24)

                if let remainingDurationText {
                    Text(remainingDurationText)
                        .font(.caption)
                        .lineLimit(1)
                        .allowsTightening(true)
                }
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    @ViewBuilder
    private var metadataRow: some View {
        HStack(alignment: .center, spacing: 6) {
            if isProgressVisible {
                progressMetadata
            } else {
                publicationDateRow
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Spacer(minLength: 0)

            BookmarkButton(iconOnly: true, readerContent: item, hiddenIfUnbookmarked: true)
                .labelStyle(.iconOnly)
                .imageScale(.small)
                .frame(width: buttonSize, height: buttonSize, alignment: .center)

            controlsRow
                .frame(width: buttonSize, height: buttonSize, alignment: .center)
        }
        .frame(height: buttonSize, alignment: .center)
        .offset(y: bottomAccessoryVerticalOffset)
        .foregroundStyle(.secondary)
        .buttonStyle(.clearBordered)
        .controlSize(.small)
        .animation(.easeInOut(duration: 0.2), value: isProgressVisible)
    }

    @ViewBuilder
    private var progressRow: some View {
        if isProgressVisible {
            publicationDateRow
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private var titleRow: some View {
        titleText
            .font(.headline)
            .lineLimit(titleLineLimit)
            .multilineTextAlignment(.leading)
            .environment(\._lineHeightMultiple, 0.875)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: Text {
        Text(displayTitle)
            .foregroundColor((viewModel.isFullArticleFinished ?? false) ? .secondary : .primary)
    }

    @ViewBuilder
    private var compactTitleRow: some View {
        titleText
            .font(.callout)
            .lineLimit(1)
            .multilineTextAlignment(.leading)
            .environment(\._lineHeightMultiple, 0.875)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var showsNewBadge: Bool {
        viewModel.hasLoadedDisplayState &&
        viewModel.hasLoadedHistoryState &&
        appearance.showsNewBadge &&
        (readerContentNewBadgeEligibleIDs?.contains(item.compoundKey) ?? true) &&
        (showsUnreadIndicator || (appearance.isEbookStyle && !isProgressVisible))
    }

    // Keep the menu's multiple entries in the deployment-compatible ViewBuilder
    // representation. New SDK ContentBuilder tuples otherwise leak TupleContent
    // metadata into this generic cell, which older SwiftUI runtimes cannot load.
    @ViewBuilder
    private var cellMenuItems: some View {
        let deletable = item as? (any DeletableReaderContent)
        if let customLeadingMenuOptions {
            customLeadingMenuOptions(self.item)
        }
        if let item = item as? ContentFile {
            CloudDriveSyncStatusView(item: item)
                .labelStyle(.titleAndIcon)
            Divider()
        }
        AnyView(self.item.bookmarkButtonView(iconOnly: false))
#if DEBUG
        videoMakerMenuItem
#endif
        if let customMenuOptions {
            customMenuOptions(self.item)
        }
        if let deletable {
            Divider()
            ReaderContentCellDeleteMenuButton(deletable: deletable)
        }
    }

    @ViewBuilder
    private var controlsRow: some View {
        if #available(iOS 16, macOS 13, *) {
            Menu {
                cellMenuItems
            } label: {
                Label("More Options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .accessibilityLabel("More Options")
        } else if #available(iOS 15, macOS 12, *) {
            Menu {
                cellMenuItems
            } label: {
                Label("More Options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("More Options")
        } else {
            Menu {
                cellMenuItems
            } label: {
                Label("More Options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .accessibilityLabel("More Options")
        }
    }

    @ViewBuilder
    private func thumbnailView(for thumbnailChoice: ThumbnailChoice, edgeLength: CGFloat? = nil) -> some View {
        let edgeLength = edgeLength ?? thumbnailEdgeLength
        Group {
            switch thumbnailChoice {
            case .image(let imageURL):
                if appearance.isEbookStyle {
                    BookCoverImageView(imageURL: imageURL, dimension: edgeLength)
                } else {
                    ReaderImage(
                        imageURL,
                        thumbnailSize: CGSize(width: edgeLength, height: edgeLength),
                        maxWidth: edgeLength,
                        minHeight: edgeLength,
                        maxHeight: edgeLength
                    )
                    .clipShape(RoundedRectangle(cornerRadius: thumbnailCornerRadius, style: .continuous))
                }
            case .icon(let sourceIconURL):
                ReaderContentThumbnailTile(
                    content: .icon(sourceIconURL, placeholder: fallbackInitial),
                    width: edgeLength,
                    height: edgeLength,
                    cornerRadius: thumbnailCornerRadius
                )
            case .initial(let letter):
                ReaderContentThumbnailTile(
                    content: .initial(letter),
                    width: edgeLength,
                    height: edgeLength,
                    cornerRadius: thumbnailCornerRadius
                )
            case .symbol(let systemName):
                ReaderContentThumbnailTile(
                    content: .symbol(systemName),
                    width: edgeLength,
                    height: edgeLength,
                    cornerRadius: thumbnailCornerRadius
                )
            }
        }
    }

    @ViewBuilder
    private var compactLayout: some View {
        HStack(alignment: .center, spacing: 10) {
            if let thumbnailChoice {
                thumbnailView(for: thumbnailChoice, edgeLength: compactThumbnailEdgeLength)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                sourceOrAuthorRow
                compactTitleRow
                progressMetadata
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(2)
            .accessibilityHidden(true)

            controlsRow
                .frame(width: buttonSize, height: buttonSize, alignment: .center)
                .foregroundStyle(.secondary)
                .buttonStyle(.clearBordered)
                .controlSize(.small)
        }
        .frame(minHeight: compactCellHeight, maxHeight: compactCellHeight, alignment: .center)
    }

    @ViewBuilder
    private var regularLayout: some View {
        HStack(alignment: .top, spacing: 12) {
            if let thumbnailChoice {
                thumbnailView(for: thumbnailChoice)
                    .accessibilityHidden(true)
            }

            Group {
                if usesPlainLayout {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            sourceOrAuthorRow

                            VStack(alignment: .leading, spacing: 6) {
                                titleRow

                                topStatusRow
                            }
                        }

                        Spacer(minLength: 4)

                        VStack(alignment: .leading, spacing: bottomBlockSpacing) {
                            progressRow
                            metadataRow
                        }
                        .offset(y: bottomBlockVerticalOffset)
                        .layoutPriority(3)
                    }
                    .frame(maxWidth: .infinity, minHeight: contentColumnHeight, maxHeight: contentColumnHeight, alignment: .top)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            sourceOrAuthorRow
                            titleRow

                            topStatusRow
                        }

                        Spacer(minLength: 4)

                        VStack(alignment: .leading, spacing: bottomBlockSpacing) {
                            progressRow
                            metadataRow
                        }
                        .offset(y: bottomBlockVerticalOffset)
                        .layoutPriority(3)
                    }
                    .frame(height: contentColumnHeight, alignment: .top)
                }
            }
            .accessibilityHidden(true)
        }
    }

    var body: some View {
        let needsHistoryObservation = !usesCompactControlSize && appearance.showsNewBadge
        let needsAnnotationObservation = !usesCompactControlSize
        Group {
            if usesCompactControlSize {
                compactLayout
            } else {
                regularLayout
            }
        }
        .frame(
            minWidth: usesCompactControlSize ? compactCellMinWidth : appearance.maxCellHeight,
            minHeight: usesCompactControlSize ? compactCellHeight : (readerContentCellStyle == .card ? effectiveCardCellHeight : nil),
            idealHeight: usesCompactControlSize ? compactCellHeight : (hasVisibleThumbnail ? (readerContentCellStyle == .card ? effectiveCardCellHeight : appearance.maxCellHeight) : nil),
            maxHeight: usesCompactControlSize ? compactCellHeight : (readerContentCellStyle == .card ? effectiveCardCellHeight : nil)
        )
        .onHover { hovered in
            guard viewModel.forceShowBookmark != hovered else { return }
            viewModel.forceShowBookmark = hovered
        }
        .task(id: ReaderContentCellDisplayLoadIdentity(
            item: item,
            includesSource: appearance.includeSource,
            readingProgressRevision: readingProgressRevision
        )) {
            try? await viewModel.load(
                item: item,
                includeSource: appearance.includeSource,
                readingProgressRevision: readingProgressRevision
            )
        }
        .task(id: needsHistoryObservation
            ? "\(item.compoundKey)|\(item.url.absoluteString)|\(ReaderContentLoader.historyRealmConfigurationGeneration)"
            : ""
        ) {
            guard needsHistoryObservation else { return }
            do {
                try await viewModel.observeHistory(for: item.url)
            } catch is CancellationError {
            } catch {
                debugPrint("Failed to observe reader-content history", error)
            }
        }
        .task(id: needsAnnotationObservation
            ? ReaderContentCellLoadIdentity(item: item, includesSource: false)
            : nil
        ) {
            guard needsAnnotationObservation else { return }
            let url = item.url
            let contentID = item.compoundKey
            await observeReaderContentCellAnnotationStatus(
                updates: { readerContentCellAnnotationStatusUpdates?(url, contentID) },
                initialStatus: { await readerContentCellAnnotationStatusLoader(url, contentID) },
                publish: { nextStatus in
                    if annotationStatus != nextStatus {
                        annotationStatus = nextStatus
                    }
                }
            )
        }
    }
}

/// Rasterizes fallback initials once per visible text and pixel size. Keeping this
/// outside the SwiftUI tile makes the fallback decorative content rather than a
/// `Text` view, so it cannot participate in the surrounding cell's text layout.
enum ReaderContentInitialImageRenderer {
    static let cacheCountLimit = 128
    static let cacheTotalCostLimit = 4 * 1_024 * 1_024

    private static let imageCache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = cacheCountLimit
        cache.totalCostLimit = cacheTotalCostLimit
        return cache
    }()

    static func render(
        initial: String,
        dimension: CGFloat,
        displayScale: CGFloat
    ) -> CGImage? {
        guard !initial.isEmpty, dimension.isFinite, dimension > 0,
              displayScale.isFinite, displayScale > 0 else { return nil }
        let scale = max(displayScale, 1)
        guard let pixelDimension = Int(exactly: (dimension * scale).rounded(.up)),
              pixelDimension > 0 else { return nil }
        let (bytesPerRow, rowOverflow) = pixelDimension.multipliedReportingOverflow(by: 4)
        let (byteCount, costOverflow) = bytesPerRow.multipliedReportingOverflow(by: pixelDimension)
        // Bound allocation itself, not just the cache's later eviction policy.
        // One decorative fallback must fit the existing total cache budget.
        guard !rowOverflow, !costOverflow, byteCount <= cacheTotalCostLimit else { return nil }
        let cacheKey = "\(initial)|\(pixelDimension)" as NSString
        if let cachedImage = imageCache.object(forKey: cacheKey) {
            return cachedImage
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelDimension,
            height: pixelDimension,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let fontSize = CGFloat(pixelDimension) * 0.42
        guard let baseFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil) else {
            return nil
        }
        let font = CTFontCreateCopyWithSymbolicTraits(
            baseFont,
            fontSize,
            nil,
            .boldTrait,
            .boldTrait
        ) ?? baseFont
        let attributedInitial = NSAttributedString(
            string: initial,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(gray: 1, alpha: 1),
            ]
        )
        let line = CTLineCreateWithAttributedString(attributedInitial)
        let glyphBounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        context.textPosition = CGPoint(
            x: (CGFloat(pixelDimension) - glyphBounds.width) / 2 - glyphBounds.minX,
            y: (CGFloat(pixelDimension) - glyphBounds.height) / 2 - glyphBounds.minY
        )
        CTLineDraw(line, context)

        guard let image = context.makeImage() else { return nil }
        imageCache.setObject(
            image,
            forKey: cacheKey,
            cost: byteCount
        )
        return image
    }

    static func resetCacheForTesting() {
        imageCache.removeAllObjects()
    }
}

private struct ReaderContentThumbnailTile: View {

    enum Content {
        case icon(URL, placeholder: String)
        case initial(String)
        case symbol(String)
    }

    @Environment(\.displayScale) private var displayScale

    let content: Content
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.secondary.opacity(0.18), Color.secondary.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            if case let .icon(iconURL, _) = content {
                if let placeholderLetter {
                    initialImage(placeholderLetter)
                }

                ReaderContentSourceIconImage(sourceIconURL: iconURL, iconSize: min(width, height) * 0.52)
            }

            if case let .symbol(systemName) = content {
                Image(systemName: systemName)
                    .font(.system(size: min(width, height) * 0.34, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.85))
            }

            if case .initial = content, let placeholderLetter {
                initialImage(placeholderLetter)
            }
        }
        .frame(width: width, height: height)
    }

    @ViewBuilder
    private func initialImage(_ initial: String) -> some View {
        if let image = ReaderContentInitialImageRenderer.render(
            initial: initial,
            dimension: min(width, height),
            displayScale: displayScale
        ) {
            Image(decorative: image, scale: displayScale)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: min(width, height), height: min(width, height))
                .foregroundStyle(Color.secondary.opacity(0.9))
        }
    }

    private var placeholderLetter: String? {
        switch content {
        case .icon(_, let placeholder):
            return placeholder.isEmpty ? nil : placeholder
        case .initial(let letter):
            return letter.isEmpty ? nil : letter
        case .symbol:
            return nil
        }
    }
}

/// SwiftUI owns cancellation through .task(id:). A detached metadata read may
/// finish afterward, so the result must still belong to the uncancelled caller.
@MainActor
func refreshReaderBookCoverWidth(
    resolve: @MainActor () async -> CGFloat,
    publish: @MainActor (CGFloat) -> Void
) async {
    guard !Task.isCancelled else { return }
    let width = await resolve()
    guard !Task.isCancelled else { return }
    publish(width)
}

public struct BookCoverImageView: View {
    public let imageURL: URL
    public let dimension: CGFloat

    @State private var renderedCoverWidth: CGFloat = 0

    public init(imageURL: URL, dimension: CGFloat) {
        self.imageURL = imageURL
        self.dimension = dimension
    }

    public var body: some View {
        Color.clear
            .frame(width: dimension, height: dimension)
            .overlay {
                ReaderImage(
                    imageURL,
                    contentMode: .fit,
                    thumbnailSize: CGSize(width: dimension, height: dimension),
                    cornerRadius: max(4, dimension / 28)
                )
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: dimension, maxHeight: dimension, alignment: .center)
            }
            .preference(key: ReaderContentBookCoverRenderedWidthPreferenceKey.self, value: renderedCoverWidth)
            .task(id: "\(imageURL.absoluteString)|\(dimension)") {
                await refreshReaderBookCoverWidth(
                    resolve: { await resolveRenderedCoverWidth(imageURL: imageURL, dimension: dimension) },
                    publish: { width in
                        if abs(width - renderedCoverWidth) >= 0.5 {
                            renderedCoverWidth = width
                        }
                    }
                )
            }
    }

    private func resolveRenderedCoverWidth(imageURL: URL, dimension: CGFloat) async -> CGFloat {
        guard dimension.isFinite, dimension > 0 else { return 0 }
        guard let pixelSize = await Self.cachedImagePixelSize(for: imageURL), pixelSize.height > 0 else {
            return 0
        }
        let aspectRatio = pixelSize.width / pixelSize.height
        guard aspectRatio.isFinite, aspectRatio > 0 else { return 0 }
        return min(dimension, dimension * aspectRatio)
    }

    private final class CachedCoverPixelSize {
        let size: CGSize

        init(_ size: CGSize) { self.size = size }
    }

    private static let coverPixelSizeCache: NSCache<NSString, CachedCoverPixelSize> = {
        let cache = NSCache<NSString, CachedCoverPixelSize>()
        cache.countLimit = 256
        return cache
    }()

    static func resetCoverPixelSizeCacheForTesting() {
        coverPixelSizeCache.removeAllObjects()
    }

    static func cachedImagePixelSize(for url: URL) async -> CGSize? {
        guard url.isFileURL else { return nil }
        return await Task.detached(priority: .utility) {
            // NSURL can cache resource values even after a same-path overwrite.
            let path = url.path
            var fileStat = stat()
            let cacheKey: NSString?
            if path.withCString({ stat($0, &fileStat) }) == 0 {
                let revision = "\(fileStat.st_mtimespec.tv_sec).\(fileStat.st_mtimespec.tv_nsec)"
                let key = "\(path)|\(fileStat.st_dev)|\(fileStat.st_ino)|\(fileStat.st_size)|\(revision)" as NSString
                if let cached = coverPixelSizeCache.object(forKey: key) {
                    return cached.size
                }
                cacheKey = key
            } else {
                cacheKey = nil
            }

            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
                return nil
            }
            var size = CGSize(width: CGFloat(width.doubleValue), height: CGFloat(height.doubleValue))
            if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
               (5...8).contains(orientation) {
                size = CGSize(width: size.height, height: size.width)
            }
            if let cacheKey {
                coverPixelSizeCache.setObject(CachedCoverPixelSize(size), forKey: cacheKey)
            }
            return size
        }.value
    }
}
