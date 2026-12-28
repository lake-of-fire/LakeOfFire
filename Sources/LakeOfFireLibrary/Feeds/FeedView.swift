import LakeOfFireWeb
import SwiftUI
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireReader
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps
import AsyncView
import Combine
import LakeKit

let feedQueue = DispatchQueue(label: "FeedQueue")



private func sortFeedEntryCollections(_ collections: [FeedEntryCollection]) -> [FeedEntryCollection] {
    collections.sorted { lhs, rhs in
        switch (lhs.order, rhs.order) {
        case let (left?, right?) where left != right:
            return left > right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            if lhs.publicationDate != rhs.publicationDate {
                return (lhs.publicationDate ?? .distantPast) > (rhs.publicationDate ?? .distantPast)
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }
}

fileprivate struct FeedGroupSeenProjection: Equatable {
    let canonicalFeedURLKey: String
    let storageIdentity: String
    let viewedCutoff: Date?
    let explicitCutoff: Date?
}

struct FeedGroupSeenRequest {
    struct Scope: Hashable {
        let target: FeedGroupSeenTarget
        let storageIdentity: String
    }

    let scope: Scope
    let configuration: Realm.Configuration
    let admission: RealmStorageAdmission

    @MainActor
    static func capture(feed: Feed) -> Self? {
        guard !feed.isInvalidated, !feed.isDeleted, !feed.isArchived, let realm = feed.realm else { return nil }
        let actor = RealmBackgroundActor.shared
        let configuration = ReaderContentLoader.feedEntryRealmConfiguration
        guard actor.realmCacheKey(for: configuration) == actor.realmCacheKey(for: realm.configuration) else {
            return nil
        }
        let admission = actor.captureStorageAdmission(for: configuration)
        let target = FeedGroupSeenTarget(sourceFeedID: feed.id, sourceCreatedAt: feed.createdAt,
                                         canonicalFeedURLKey: feed.canonicalFollowingFeedURLKey)
        return Self(scope: Scope(target: target, storageIdentity: admission.scopeIdentity),
                    configuration: configuration, admission: admission)
    }

    var isCurrentStore: Bool {
        admission.matchesCurrentStorageIdentity {
            RealmBackgroundActor.shared.realmCacheKey(for: ReaderContentLoader.feedEntryRealmConfiguration)
        }
    }
}

@MainActor
final class FeedGroupSeenCoordinator: ObservableObject {
    @Published private(set) var receipts: [FeedGroupSeenIntent: FeedGroupSeenReceipt] = [:]
    @Published private(set) var errorMessage: String?

    private struct Command {
        let request: FeedGroupSeenRequest
        let intent: FeedGroupSeenIntent
        let markedAt: Date
    }

    private var scope: FeedGroupSeenRequest.Scope?
    private var activeCommands: [FeedGroupSeenIntent: (id: UUID, task: Task<Void, Never>)] = [:]
    private var failedCommand: Command?

    func updateScope(_ scope: FeedGroupSeenRequest.Scope?) {
        guard self.scope != scope else { return }
        self.scope = scope
        retireCommands()
        receipts = [:]
    }

    func retire(scope expectedScope: FeedGroupSeenRequest.Scope?) {
        guard scope == expectedScope else { return }
        scope = nil
        retireCommands()
    }

    private func retireCommands() {
        let viewedTask = activeCommands[.viewed]?.task
        activeCommands.removeAll()
        viewedTask?.cancel()
        dismissFailure()
    }

    @discardableResult
    func submit(_ request: FeedGroupSeenRequest, intent: FeedGroupSeenIntent) -> Task<Void, Never>? {
        execute(Command(request: request, intent: intent, markedAt: Date()))
    }

    func retry() {
        guard let failedCommand else { return }
        execute(failedCommand)
    }

    func dismissFailure() {
        failedCommand = nil
        errorMessage = nil
    }

    @discardableResult
    private func execute(_ command: Command) -> Task<Void, Never>? {
        let request = command.request
        let intent = command.intent
        guard scope == request.scope, request.isCurrentStore, activeCommands[intent] == nil else { return nil }
        dismissFailure()
        guard scope == request.scope, activeCommands[intent] == nil else { return nil }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.activeCommands[intent]?.id == id {
                    self?.activeCommands[intent] = nil
                }
            }
            do {
                let receipt = try await FeedGroupSeenCommand.perform(
                    target: request.scope.target, intent: intent, configuration: request.configuration,
                    storageAdmission: request.admission, markedAt: command.markedAt
                )
                guard let self, activeCommands[intent]?.id == id, scope == request.scope,
                      request.isCurrentStore, !Task.isCancelled else { return }
                if receipts[intent].map({ $0.markedAt < receipt.markedAt }) ?? true {
                    receipts[intent] = receipt
                }
            } catch {
                guard let self, activeCommands[intent]?.id == id, scope == request.scope,
                      request.isCurrentStore, !Task.isCancelled else { return }
                failedCommand = command
                errorMessage = error.localizedDescription
            }
        }
        activeCommands[intent] = (id, task)
        return task
    }
}

@MainActor
public class FeedViewModel: ObservableObject {
    @Published var entries: [FeedEntry]? = nil
    @Published var collections: [FeedEntryCollection]? = nil
    @Published var isFeedGroupFollowed = false
    @Published fileprivate var groupSeenProjection: FeedGroupSeenProjection?

    private static var recentAutomaticFetchAttempts: [UUID: Date] = [:]
    private static let automaticFetchAttemptSuppressionInterval: TimeInterval = 60
    private let canonicalFeedURLKey: String
    
    @RealmBackgroundActor
    private var cancellables = Set<AnyCancellable>()

    @MainActor
    private func reloadEntries(feedID: UUID, reason: String) async {
        do {
            let realm = try await RealmWriteExecutionProtection.open(configuration: ReaderContentLoader.feedEntryRealmConfiguration)
            let feedIDs = Feed.activeFeedGroupIDs(
                canonicalFeedURLKey: canonicalFeedURLKey,
                in: realm,
                fallback: feedID
            )
            let entries = Array(
                realm.objects(FeedEntry.self)
                    .where { $0.feedID.in(feedIDs) && !$0.isDeleted }
            )
            self.entries = Feed.deduplicatedEntries(entries)
        } catch {
        }
    }

    @MainActor
    private func reloadCollections(feedID: UUID, reason: String) async {
        do {
            let realm = try await RealmWriteExecutionProtection.open(configuration: ReaderContentLoader.feedEntryRealmConfiguration)
            let feedIDs = Feed.activeFeedGroupIDs(
                canonicalFeedURLKey: canonicalFeedURLKey,
                in: realm,
                fallback: feedID
            )
            collections = sortFeedEntryCollections(Array(
                realm.objects(FeedEntryCollection.self)
                    .where { $0.feedID.in(feedIDs) && !$0.isDeleted }
            ))
        } catch {
        }
    }

    @MainActor
    private func reloadFollowedStatus(reason: String) async {
        do {
            let configuration = ReaderContentLoader.feedEntryRealmConfiguration
            let realmActor = RealmBackgroundActor.shared
            let admission = realmActor.captureStorageAdmission(for: configuration)
            let realm = try await RealmWriteExecutionProtection.open(configuration: configuration)
            guard !Task.isCancelled, admission.matchesCurrentStorageIdentity({
                realmActor.realmCacheKey(for: ReaderContentLoader.feedEntryRealmConfiguration)
            }) else { return }
            let groupFeeds = realm.objects(Feed.self)
                .where { !$0.isDeleted }
                .filter { $0.canonicalFollowingFeedURLKey == self.canonicalFeedURLKey }
            isFeedGroupFollowed = groupFeeds.contains(where: \.isFollowed)
            let activeFeeds = groupFeeds.lazy.filter { !$0.isArchived }
            let seen = FeedGroupSeenProjection(
                canonicalFeedURLKey: canonicalFeedURLKey, storageIdentity: admission.scopeIdentity,
                viewedCutoff: activeFeeds.compactMap(\.lastViewedAt).max(),
                explicitCutoff: activeFeeds.compactMap(\.lastSeenFeedEntriesAt).max()
            )
            if groupSeenProjection != seen { groupSeenProjection = seen }
        } catch {
        }
    }
    
    public init(feed: Feed) {
        entries = feed.getEntries().map { Feed.deduplicatedEntries($0) }
        collections = feed.getCollections()
        isFeedGroupFollowed = feed.isFollowed
        canonicalFeedURLKey = feed.canonicalFollowingFeedURLKey
        let feedID = feed.id
        let canonicalFeedURLKey = canonicalFeedURLKey
        Task { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: ReaderContentLoader.feedEntryRealmConfiguration) 
            let feedIDs = Feed.activeFeedGroupIDs(
                canonicalFeedURLKey: canonicalFeedURLKey,
                in: realm,
                fallback: feedID
            )
            realm.objects(FeedEntry.self)
                .where { $0.feedID.in(feedIDs) && !$0.isDeleted }
                .collectionPublisher
                .subscribe(on: feedQueue)
                .map { @Sendable _ in }
                .debounce(for: .seconds(0.3), scheduler: feedQueue)
                .receive(on: feedQueue)
                .sink(receiveCompletion: { @Sendable _ in}, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.reloadEntries(feedID: feedID, reason: "entriesChanged")
                    }
                })
                .store(in: &cancellables)

            realm.objects(FeedEntryCollection.self)
                .where { $0.feedID.in(feedIDs) && !$0.isDeleted }
                .collectionPublisher
                .subscribe(on: feedQueue)
                .map { @Sendable _ in }
                .debounce(for: .seconds(0.3), scheduler: feedQueue)
                .receive(on: feedQueue)
                .sink(receiveCompletion: { @Sendable _ in}, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.reloadCollections(feedID: feedID, reason: "collectionsChanged")
                    }
                })
                .store(in: &cancellables)

            realm.objects(Feed.self)
                .where { !$0.isDeleted }
                .collectionPublisher
                .subscribe(on: feedQueue)
                .map { @Sendable _ in }
                .debounce(for: .seconds(0.3), scheduler: feedQueue)
                .receive(on: feedQueue)
                .sink(receiveCompletion: { @Sendable _ in}, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.reloadFollowedStatus(reason: "feedsChanged")
                        await self?.reloadEntries(feedID: feedID, reason: "feedsChanged")
                        await self?.reloadCollections(feedID: feedID, reason: "feedsChanged")
                    }
                })
                .store(in: &cancellables)
        }
        Task { @MainActor [weak self] in
            await self?.reloadFollowedStatus(reason: "init")
            await self?.reloadEntries(feedID: feedID, reason: "init")
            await self?.reloadCollections(feedID: feedID, reason: "init")
        }
    }
    
    @MainActor
    public func fetchIfNeeded(feed: Feed, force: Bool) async throws {
        if force {
            try await feed.fetch()
            await reloadEntries(feedID: feed.id, reason: "forceFetchComplete")
            return
        }

        guard feed.shouldRefreshAutomaticallyOnFeedAppear else {
            return
        }

        let now = Date()
        if let lastAttempt = Self.recentAutomaticFetchAttempts[feed.id],
           now.timeIntervalSince(lastAttempt) < Self.automaticFetchAttemptSuppressionInterval {
            await reloadEntries(feedID: feed.id, reason: "skipRecentAttempt")
            return
        }

        Self.recentAutomaticFetchAttempts[feed.id] = now
        try await feed.fetch()
        await reloadEntries(feedID: feed.id, reason: "autoFetchComplete")
    }
}

@MainActor
private func feedGroupSeenCutoff(
    feed: Feed, request: FeedGroupSeenRequest?, viewModel: FeedViewModel,
    receipts: [FeedGroupSeenIntent: FeedGroupSeenReceipt], includingViewed: Bool = false
) -> Date? {
    guard let request, request.isCurrentStore else { return nil }
    let scope = request.scope
    let projection: FeedGroupSeenProjection? = viewModel.groupSeenProjection.flatMap { candidate in
        guard candidate.canonicalFeedURLKey == scope.target.canonicalFeedURLKey,
              candidate.storageIdentity == scope.storageIdentity else { return nil }
        return candidate
    }
    func committedDate(for intent: FeedGroupSeenIntent) -> Date? {
        guard let receipt = receipts[intent], receipt.target == scope.target,
              receipt.storageIdentity == scope.storageIdentity else { return nil }
        return receipt.markedAt
    }
    var dates = [feed.lastSeenFeedEntriesAt, projection?.explicitCutoff, committedDate(for: .allEntries)]
    if includingViewed {
        dates += [feed.lastViewedAt, projection?.viewedCutoff, committedDate(for: .viewed)]
    }
    return dates.compactMap { $0 }.max()
}

@MainActor
private func feedGroupNewBadgeIDs(entries: [FeedEntry], through cutoff: Date?) -> Set<String> {
    Set(entries.lazy.filter { entry in cutoff.map { entry.createdAt > $0 } ?? true }.map(\.compoundKey))
}

struct FeedInitialEntryNavigation {
    struct Target: Equatable, Hashable {
        let feedID: UUID
        let entryID: String?
    }

    struct Mount: Hashable {
        let target: Target
        let id = UUID()

        init(target: Target) {
            self.target = target
        }
    }

    private var currentMount: Mount?
    private var target: Target?
    private var isConsumed = false

    mutating func mount(_ target: Target) -> Mount {
        if self.target != target {
            self.target = target
            isConsumed = false
        }
        let mount = Mount(target: target)
        currentMount = mount
        return mount
    }

    mutating func unmount(_ mount: Mount) {
        guard isCurrent(mount) else { return }
        currentMount = nil
    }

    func isCurrent(_ mount: Mount) -> Bool {
        currentMount == mount
    }

    func scrollEntryID(for mount: Mount) -> String? {
        guard isCurrent(mount), !isConsumed else { return nil }
        return mount.target.entryID
    }

    mutating func takeSelection(forLoadedEntry entryID: String, mount: Mount) -> String? {
        guard scrollEntryID(for: mount) == entryID else { return nil }
        isConsumed = true
        return entryID
    }

    mutating func admitListSelection(_ entryID: String?, mount: Mount) -> Bool {
        guard isCurrent(mount) else { return false }
        if entryID != nil {
            isConsumed = true
        }
        return true
    }
}

private struct FeedInitialEntryMount<Content: View>: View {
    let target: FeedInitialEntryNavigation.Target
    @Binding var navigation: FeedInitialEntryNavigation
    let content: (FeedInitialEntryNavigation.Mount) -> Content
    @State private var mount: FeedInitialEntryNavigation.Mount?

    init(
        target: FeedInitialEntryNavigation.Target,
        navigation: Binding<FeedInitialEntryNavigation>,
        @ViewBuilder content: @escaping (FeedInitialEntryNavigation.Mount) -> Content
    ) {
        self.target = target
        _navigation = navigation
        self.content = content
    }

    var body: some View {
        ZStack {
            if let mount {
                content(mount)
            }
        }
        .onAppear {
            // Renew callback authority without replacing the existing list.
            mount = navigation.mount(target)
        }
        .onDisappear {
            guard let mount else { return }
            navigation.unmount(mount)
        }
    }
}

@MainActor
public struct FeedView: View {
    @ObservedRealmObject var feed: Feed
    @ObservedObject var viewModel: FeedViewModel
    var isHorizontal = false
    var showsToolbar = true
    var initialScrollEntryID: String?
    @State private var showsReaderContentNewBadges = true
    @State private var initialEntryNavigation = FeedInitialEntryNavigation()
    @StateObject private var seenCoordinator = FeedGroupSeenCoordinator()
    @Environment(\.contentSelection) private var contentSelection
#if os(iOS)
    @Environment(\.editMode) private var editMode
#endif

    private var entries: [FeedEntry] {
        viewModel.entries ?? []
    }

    private func groupSeenCutoff(for request: FeedGroupSeenRequest?, includingViewed: Bool = false) -> Date? {
        feedGroupSeenCutoff(feed: feed, request: request, viewModel: viewModel,
                            receipts: seenCoordinator.receipts, includingViewed: includingViewed)
    }

    private func showsMarkAllAsSeenAction(request: FeedGroupSeenRequest?) -> Bool {
        guard request != nil, feed.showsUnseenBadge, let latest = entries.map(\.createdAt).max() else {
            return false
        }
        return groupSeenCutoff(for: request).map { latest > $0 } ?? true
    }

    private var allowsVideoMakerSelection: Bool {
#if DEBUG
        true
#else
        false
#endif
    }

#if DEBUG
    private var showsSelectionInOverflowMenu: Bool {
#if os(iOS)
        if #available(iOS 26, *) {
            return true
        }
        return false
#else
        return false
#endif
    }

    private var showsSelectionToolbarButton: Bool {
#if os(iOS)
        !showsSelectionInOverflowMenu
#else
        false
#endif
    }
#endif

#if DEBUG && os(iOS)
    private func setSelectionModeActive(_ isActive: Bool) {
        editMode?.wrappedValue = isActive ? .active : .inactive
    }
#endif

    private var initialEntryTarget: FeedInitialEntryNavigation.Target {
        .init(feedID: feed.id, entryID: initialScrollEntryID)
    }

    private func feedListSelection(for mount: FeedInitialEntryNavigation.Mount) -> Binding<String?> {
        Binding(
            get: {
                initialEntryNavigation.isCurrent(mount) ? contentSelection.wrappedValue : nil
            },
            set: { selection in
                // A retired list can still finish a detached selection refresh.
                guard initialEntryNavigation.admitListSelection(selection, mount: mount) else { return }
                contentSelection.wrappedValue = selection
            }
        )
    }

    @ViewBuilder
    private func feedContent(entries: [FeedEntry], request: FeedGroupSeenRequest?) -> some View {
        let entryIDs = entries.map(\.compoundKey)
        let eligibleIDs = showsReaderContentNewBadges && feed.showsUnseenBadge
            ? feedGroupNewBadgeIDs(entries: entries, through: groupSeenCutoff(for: request)) : []
        let collections = viewModel.collections ?? []
        let target = initialEntryTarget
        Group {
            if isHorizontal {
                ReaderContentHorizontalList(
                    contents: entries,
                    sortOrder: .publicationDate,
                    includeSource: false,
                    contentSelection: contentSelection
                ) {
                    EmptyView()
                }
                .id("feed-horizontal-\(feed.id.uuidString)")
                .animation(.easeInOut(duration: 0.25), value: entryIDs)
            } else {
                FeedInitialEntryMount(target: target, navigation: $initialEntryNavigation) { mount in
                    ReaderContentList(
                        contents: entries,
                        sortOrder: .publicationDate,
                        includeSource: false,
                        entrySelection: feedListSelection(for: mount),
                        useDefaultRowInsets: true,
                        showsNewBadges: showsReaderContentNewBadges,
                        separateRowsIntoSections: true,
                        allowEditing: allowsVideoMakerSelection,
                        scrollTargetID: initialEntryNavigation.scrollEntryID(for: mount),
                        supplementarySections: {
                            if !collections.isEmpty {
                                Section {
                                    ForEach(collections) { collection in
                                        NavigationLink {
                                            FeedEntryCollectionView(
                                                collection: collection, feed: feed, viewModel: viewModel,
                                                seenCoordinator: seenCoordinator
                                            )
                                        } label: {
                                            FeedEntryCollectionCell(collection: collection)
                                        }
                                    }
                                } header: {
                                    Text("Collections")
                                }
                            }
                        },
                        headerView: {
                            EmptyView()
                        },
                        emptyStateView: {
                            EmptyStateBoxView(
                                title: Text("No Entries Available"),
                                text: Text("This feed is empty. Try refreshing or checking back later."),
                                systemImageName: "newspaper.fill"
                            )
                        }
                    )
                    .onOwnedScrollTarget(id: mount.id, isCurrent: {
                        initialEntryNavigation.scrollEntryID(for: mount) != nil
                    }, didScroll: { entryID in
                        guard let entryID = initialEntryNavigation.takeSelection(
                            forLoadedEntry: entryID, mount: mount
                        ) else { return }
                        contentSelection.wrappedValue = entryID
                    })
                    .animation(.easeInOut(duration: 0.25), value: entryIDs)
#if os(iOS)
                    .listStyle(.insetGrouped)
#endif
                }
                .id(target)
            }
        }
        .readerContentNewBadgeEligibleIDs(eligibleIDs)
    }

    public var body: some View {
        let currentEntries = viewModel.entries
        let isFeedGroupFollowed = viewModel.isFeedGroupFollowed
        let allowsFollowing = feed.entryContentKind != .contentListing
        let showInitialContent = !(currentEntries?.isEmpty ?? true)
        let seenRequest = FeedGroupSeenRequest.capture(feed: feed)
        AsyncView(operation: { forceRefreshRequested in
            try await viewModel.fetchIfNeeded(feed: feed, force: forceRefreshRequested)
        }, showInitialContent: showInitialContent) { _ in
            let contentEntries = viewModel.entries
            if let contentEntries {
                feedContent(entries: contentEntries, request: seenRequest)
            } else {
                Color.clear
            }
        }
        .task(id: seenRequest?.scope) {
            guard !Task.isCancelled else { return }
            seenCoordinator.updateScope(seenRequest?.scope)
            guard let seenRequest, !Task.isCancelled else { return }
            let cutoff = groupSeenCutoff(for: seenRequest, includingViewed: true)
            let hasNewEntries = entries.contains { entry in cutoff.map { entry.createdAt > $0 } ?? true }
            if hasNewEntries || feed.shouldMarkAsViewedOnAppear {
                seenCoordinator.submit(seenRequest, intent: .viewed)
            }
        }
        .onDisappear { seenCoordinator.retire(scope: seenRequest?.scope) }
        .alert("Couldn’t Update Feed", isPresented: Binding(
            get: { seenCoordinator.errorMessage != nil },
            set: { if !$0 { seenCoordinator.dismissFailure() } }
        )) {
            Button("Retry") { seenCoordinator.retry() }
            Button("Cancel", role: .cancel) { seenCoordinator.dismissFailure() }
        } message: {
            Text(seenCoordinator.errorMessage ?? "")
        }
        .toolbar {
            ToolbarItem(placement: toolbarTrailingPlacement) {
#if DEBUG
#if os(iOS)
                if showsToolbar,
                   !isHorizontal,
                   !(currentEntries?.isEmpty ?? true),
                   showsSelectionToolbarButton {
                    EditButton()
                }
#endif
#else
                EmptyView()
#endif
            }
            ToolbarItem(placement: toolbarTrailingPlacement) {
                if showsToolbar {
                    Menu {
                        if allowsFollowing {
                            Section {
                                Button {
                                    Task { @MainActor in
                                        try? await setFollowed(!isFeedGroupFollowed)
                                    }
                                } label: {
                                    Label(isFeedGroupFollowed ? "Following" : "Follow", systemImage: isFeedGroupFollowed ? "checkmark" : "plus")
                                }
                            }
                        }
#if DEBUG
                        if !isHorizontal && !(currentEntries?.isEmpty ?? true) {
#if os(iOS)
                            if showsSelectionInOverflowMenu {
                                Button {
                                    setSelectionModeActive(editMode?.wrappedValue == .inactive)
                                } label: {
                                    Label(editMode?.wrappedValue == .inactive ? "Select" : "Done", systemImage: "checklist")
                                }
                            }
#endif
                        }
#endif
                        if let seenRequest, showsMarkAllAsSeenAction(request: seenRequest) {
                            Button("Mark All as Seen") {
                                seenCoordinator.submit(seenRequest, intent: .allEntries)
                            }
                        }
                        Toggle(isOn: $showsReaderContentNewBadges) {
                            Text("Show New Badge")
                        }
                    } label: {
                        Label("More Options", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                    }
                    .modifier {
                        if #available(iOS 16, macOS 13, *) {
                            $0.menuIndicator(.hidden)
                        } else {
                            $0
                        }
                    }
                }
            }
        }
#if os(iOS)
        .navigationBarTitleDisplayMode(.automatic)
#endif
    }
    
    public init(feed: Feed, viewModel: FeedViewModel, isHorizontal: Bool = false, showsToolbar: Bool = true, initialScrollEntryID: String? = nil) {
        self.feed = feed
        self.viewModel = viewModel
        self.isHorizontal = isHorizontal
        self.showsToolbar = showsToolbar
        self.initialScrollEntryID = initialScrollEntryID
    }

    private var toolbarTrailingPlacement: ToolbarItemPlacement {
#if os(macOS)
        .automatic
#else
        .navigationBarTrailing
#endif
    }

    @MainActor
    private func setFollowed(_ isFollowed: Bool) async throws {
        guard feed.entryContentKind != .contentListing else { return }
        let canonicalFeedURLKey = feed.canonicalFollowingFeedURLKey
        try await Realm.asyncWrite(configuration: ReaderContentLoader.feedEntryRealmConfiguration) { realm in
            try Feed.setFollowingStatusForFeedGroup(
                canonicalFeedURLKey: canonicalFeedURLKey,
                isFollowed: isFollowed,
                in: realm
            )
        }
    }
}

private struct FeedEntryCollectionCell: View {
    @ObservedRealmObject var collection: FeedEntryCollection

    var body: some View {
        HStack(spacing: 12) {
            if let imageUrl = collection.imageUrl {
                AsyncImage(url: imageUrl) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        Rectangle()
                            .fill(Color.secondary.opacity(0.18))
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(collection.title)
                    .font(.headline)
                    .lineLimit(2)
                if let metadataText {
                    Text(metadataText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var metadataText: String? {
        if let publicationDate = collection.publicationDate {
            return publicationDate.formatted(date: .abbreviated, time: .omitted)
        }
        return collection.summary
    }
}

private struct FeedEntryCollectionHeader: View {
    @ObservedRealmObject var collection: FeedEntryCollection
    let titleVisibilityCoordinateSpaceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let imageUrl = collection.imageUrl {
                AsyncImage(url: imageUrl) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        Rectangle()
                            .fill(Color.secondary.opacity(0.18))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(collection.title)
                    .font(.title3.weight(.semibold))
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: FeedEntryCollectionTitleVisibilityPreferenceKey.self,
                                value: proxy.frame(in: .named(titleVisibilityCoordinateSpaceName)).maxY
                            )
                        }
                    }
                if let publicationDate = collection.publicationDate {
                    Text(publicationDate.formatted(date: .abbreviated, time: .omitted))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let summary = collection.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 8)
    }
}

private struct FeedEntryCollectionTitleVisibilityPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

@MainActor
private struct FeedEntryCollectionView: View {
    @ObservedRealmObject var collection: FeedEntryCollection
    @ObservedRealmObject var feed: Feed
    @ObservedObject var viewModel: FeedViewModel
    @ObservedObject var seenCoordinator: FeedGroupSeenCoordinator
    @Environment(\.contentSelection) private var contentSelection
    @State private var showsReaderContentNewBadges = true
    @State private var showsInlineNavigationTitle = false

    private let titleVisibilityCoordinateSpaceName = "FeedEntryCollectionTitleVisibility"

    private var entries: [FeedEntry] {
        (viewModel.entries ?? []).filter { $0.feedEntryCollectionKey == collection.compoundKey }
    }

    var body: some View {
        let request = FeedGroupSeenRequest.capture(feed: feed)
        let cutoff = feedGroupSeenCutoff(feed: feed, request: request, viewModel: viewModel,
                                         receipts: seenCoordinator.receipts)
        let eligibleIDs = showsReaderContentNewBadges && feed.showsUnseenBadge
            ? feedGroupNewBadgeIDs(entries: entries, through: cutoff) : []
        ReaderContentList(
            contents: entries,
            sortOrder: .publicationDate,
            includeSource: false,
            entrySelection: contentSelection,
            useDefaultRowInsets: true,
            showsNewBadges: showsReaderContentNewBadges,
            separateRowsIntoSections: true,
            rendersHeaderViewInSectionHeader: true,
            supplementarySections: {
                EmptyView()
            },
            headerView: {
                FeedEntryCollectionHeader(
                    collection: collection,
                    titleVisibilityCoordinateSpaceName: titleVisibilityCoordinateSpaceName
                )
            },
            emptyStateView: {
                EmptyStateBoxView(
                    title: Text("No Entries Available"),
                    text: Text("This collection is empty. Try refreshing or checking back later."),
                    systemImageName: "newspaper.fill"
                )
            }
        )
        .readerContentNewBadgeEligibleIDs(eligibleIDs)
        .coordinateSpace(name: titleVisibilityCoordinateSpaceName)
        .onPreferenceChange(FeedEntryCollectionTitleVisibilityPreferenceKey.self) { titleMaxY in
            showsInlineNavigationTitle = titleMaxY <= 0
        }
        .navigationTitle(navigationTitle)
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .listStyle(.insetGrouped)
#endif
        .toolbar {
            ToolbarItem(placement: toolbarTrailingPlacement) {
                Menu {
                    Toggle(isOn: $showsReaderContentNewBadges) {
                        Text("Show New Badge")
                    }
                } label: {
                    Label("More Options", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
            }
        }
    }

    private var toolbarTrailingPlacement: ToolbarItemPlacement {
#if os(macOS)
        .automatic
#else
        .navigationBarTrailing
#endif
    }

    private var navigationTitle: String {
#if os(iOS)
        showsInlineNavigationTitle ? collection.title : ""
#else
        collection.title
#endif
    }
}
