import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContent
import LakeOfFireCore
//
//  BookmarkButton.swift
//  ManabiReader
//
//  Created by Alex Ehlke on 9/25/22.
//  Copyright © 2022 John A Ehlke. All rights reserved.
//

import SwiftUI
import RealmSwift
import SwiftUIWebView
import RealmSwiftGaps
import Combine
import SwiftUtilities

fileprivate struct BookmarkMenuLabel: View {
    let isBookmarked: Bool

    var body: some View {
        if isBookmarked {
            Label("Saved for Later", systemImage: "bookmark.fill")
        } else {
            Label("Save for Later", systemImage: "bookmark")
        }
    }
}

/// Shared unfiltered Realm collection observer projecting immutable snapshots onto `@MainActor`.
/// Handles newly created Realm files (`:missing` -> `<inode>`), storage replacement resubscription,
/// and open-failure recovery without leaving consumers stuck in `.loading`.
@MainActor
final class RealmCollectionProjectionCache<ObjectType: Object, Snapshot: Equatable & Sendable> {
    enum State: Equatable {
        case idle
        case loading(cacheKey: String)
        case loaded(cacheKey: String, snapshot: Snapshot)
        case failed
    }

    let stateSubject = CurrentValueSubject<State, Never>(.idle)
    var onStateChange: (@MainActor (State) -> Void)?

    private let queue: DispatchQueue
    private let debounceInterval: DispatchQueue.SchedulerTimeType.Stride
    private let configurationProvider: @Sendable () -> Realm.Configuration
    private let projectSnapshot: @RealmBackgroundActor @Sendable (Realm) -> Snapshot
    private let onError: (@Sendable (Error) -> Void)?

    @RealmBackgroundActor private var subscription: (generation: UInt64, token: AnyCancellable)?
    private var activeRealmCacheKey: String?
    private(set) var observationGeneration: UInt64 = 0
    private var observationTask: Task<Void, Never>?

    init(
        queue: DispatchQueue,
        debounceInterval: DispatchQueue.SchedulerTimeType.Stride,
        configurationProvider: @escaping @Sendable () -> Realm.Configuration,
        projectSnapshot: @escaping @RealmBackgroundActor @Sendable (Realm) -> Snapshot,
        onError: (@Sendable (Error) -> Void)? = nil
    ) {
        self.queue = queue
        self.debounceInterval = debounceInterval
        self.configurationProvider = configurationProvider
        self.projectSnapshot = projectSnapshot
        self.onError = onError
    }

    private func updateState(_ next: State) {
        guard stateSubject.value != next else { return }
        stateSubject.send(next)
        onStateChange?(next)
    }

    private var retriedStream = false

    // A terminated publisher will never deliver another update. Reinstall
    // once, preserving the current snapshot while the same store reopens.
    // Repeated failures wait for a new consumer instead of spinning.
    func observationEnded(generation: UInt64) {
        guard observationGeneration == generation else { return }
        observationGeneration &+= 1
        observationTask?.cancel()
        observationTask = nil
        if retriedStream {
            // A failed refresh can end an otherwise live publisher. Only
            // release that generation, even if a new consumer opens first.
            Task { @RealmBackgroundActor [weak self] in
                guard let self, self.subscription?.generation == generation else { return }
                self.subscription = nil
            }
            updateState(.failed)
        } else {
            startObservation(retrying: true)
        }
    }

    func ensureObservingCurrentConfiguration() {
        startObservation(retrying: false)
    }

    private func startObservation(retrying: Bool) {
        let configurationProvider = self.configurationProvider
        let queue = self.queue
        let debounceInterval = self.debounceInterval
        let projectSnapshot = self.projectSnapshot
        let onError = self.onError

        let configuration = configurationProvider()
        let initialCacheKey = RealmBackgroundActor.shared.realmCacheKey(for: configuration)
        guard activeRealmCacheKey != initialCacheKey || observationTask == nil else { return }

        let keyChanged = activeRealmCacheKey != initialCacheKey
        // Repeated reads from cells sharing a stream cannot rearm its retry.
        retriedStream = retrying && !keyChanged
        activeRealmCacheKey = initialCacheKey
        observationGeneration &+= 1
        let generation = observationGeneration
        if keyChanged || stateSubject.value == .idle || stateSubject.value == .failed {
            updateState(.loading(cacheKey: initialCacheKey))
        }

        observationTask?.cancel()
        observationTask = Task { @RealmBackgroundActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.subscription = nil
            do {
                let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: configuration,
                    storageAdmission: admission
                )
                try Task.checkCancellation()
                // Capture the post-open cache key so a newly created Realm file's
                // `:missing` -> `<inode>` transition updates `activeRealmCacheKey`
                // and matches subsequent notification checks.
                let admittedCacheKey = RealmBackgroundActor.shared.realmCacheKey(for: configuration)
                guard admission.matchesCurrentStorageIdentity({ admittedCacheKey }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.observationGeneration == generation else { return false }
                    self.activeRealmCacheKey = admittedCacheKey
                    if case .loading = self.stateSubject.value {
                        self.updateState(.loading(cacheKey: admittedCacheKey))
                    }
                    return true
                }
                guard stillCurrent, !Task.isCancelled else { return }

                let token = realm.objects(ObjectType.self)
                    .collectionPublisher
                    .subscribe(on: queue)
                    .map { @Sendable _ in }
                    .debounceLeadingTrailing(for: debounceInterval, scheduler: queue)
                    .receive(on: queue)
                    .sink(receiveCompletion: { @Sendable [weak self] _ in
                        Task { @MainActor [weak self] in
                            self?.observationEnded(generation: generation)
                        }
                    }, receiveValue: { @Sendable [weak self] _ in
                        Task { @RealmBackgroundActor [weak self] in
                            guard let self, self.subscription?.generation == generation, !Task.isCancelled else { return }
                            do {
                                guard admission.matchesCurrentStorageIdentity({
                                    RealmBackgroundActor.shared.realmCacheKey(for: configuration)
                                }),
                                RealmBackgroundActor.shared.realmCacheKey(
                                    for: configurationProvider()
                                ) == admittedCacheKey else {
                                    await MainActor.run { [weak self] in
                                        guard let self, self.observationGeneration == generation else { return }
                                        self.activeRealmCacheKey = nil
                                        self.observationTask = nil
                                        self.ensureObservingCurrentConfiguration()
                                    }
                                    return
                                }
                                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                                    for: configuration,
                                    storageAdmission: admission
                                )
                                try Task.checkCancellation()
                                guard self.subscription?.generation == generation else { return }
                                await self.refresh(
                                    from: realm,
                                    generation: generation,
                                    expectedCacheKey: admittedCacheKey,
                                    projectSnapshot: projectSnapshot
                                )
                            } catch {
                                await self.observationEnded(generation: generation)
                            }
                        }
                    })
                self.subscription = (generation, token)
                await self.refresh(
                    from: realm,
                    generation: generation,
                    expectedCacheKey: admittedCacheKey,
                    projectSnapshot: projectSnapshot
                )
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.observationGeneration == generation else { return }
                    self.activeRealmCacheKey = nil
                    self.observationTask = nil
                    self.updateState(.failed)
                }
                onError?(error)
            }
        }
    }

    @RealmBackgroundActor
    private func refresh(
        from realm: Realm,
        generation: UInt64,
        expectedCacheKey: String,
        projectSnapshot: @RealmBackgroundActor (Realm) -> Snapshot
    ) async {
        // Notifications arrive on `queue`. Advance the actor's cached Realm
        // before deriving the projected snapshot.
        if !realm.isInWriteTransaction { realm.refresh() }
        let snapshot = projectSnapshot(realm)
        await MainActor.run { [weak self] in
            guard let self,
                  self.observationGeneration == generation,
                  self.activeRealmCacheKey == expectedCacheKey else { return }
            guard RealmBackgroundActor.shared.realmCacheKey(for: self.configurationProvider()) == expectedCacheKey else {
                self.ensureObservingCurrentConfiguration()
                return
            }
            self.updateState(.loaded(cacheKey: expectedCacheKey, snapshot: snapshot))
        }
    }
}

let bookmarksQueue = DispatchQueue(label: "BookmarksQueue")

@MainActor
public final class BookmarkStatusCache: ObservableObject {
    public static let shared = BookmarkStatusCache()

    @Published private var bookmarks: Set<ReaderBookmarkIdentity> = []
    private let projectionCache: RealmCollectionProjectionCache<Bookmark, Set<ReaderBookmarkIdentity>>

    init() {
        projectionCache = RealmCollectionProjectionCache(
            queue: bookmarksQueue,
            debounceInterval: .seconds(0.2),
            configurationProvider: { ReaderContentLoader.bookmarkRealmConfiguration },
            projectSnapshot: { realm in
                Set(realm.objects(Bookmark.self).where { !$0.isDeleted }.map { ReaderBookmarkIdentity($0) })
            },
            onError: { error in
                print(error)
            }
        )
        projectionCache.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .loading:
                if !self.bookmarks.isEmpty {
                    self.bookmarks = []
                }
            case let .loaded(_, snapshot):
                if self.bookmarks != snapshot {
                    self.bookmarks = snapshot
                }
            case .failed:
                self.bookmarks = []
            case .idle:
                break
            }
        }
    }

    public func startIfNeeded() {
        projectionCache.ensureObservingCurrentConfiguration()
    }

    public func isBookmarked(_ readerContent: any ReaderContentProtocol) -> Bool {
        guard !readerContent.isInvalidated else { return false }
        return bookmarks.contains(ReaderBookmarkIdentity(readerContent))
    }

    public func setIsBookmarked(_ isBookmarked: Bool, for readerContent: any ReaderContentProtocol) {
        guard !readerContent.isInvalidated else { return }
        let identity = ReaderBookmarkIdentity(readerContent)
        guard bookmarks.contains(identity) != isBookmarked else {
            return
        }
        if isBookmarked {
            bookmarks.insert(identity)
        } else {
            bookmarks.remove(identity)
        }
    }
}

struct BookmarkActionPresentation {
    struct Request: Equatable {
        let id: UUID
        let contentKey: String
    }

    private var current: Request?
    private(set) var failure: Request?

    mutating func begin(contentKey: String) -> Request {
        let request = Request(id: UUID(), contentKey: contentKey)
        current = request
        failure = nil
        return request
    }

    @discardableResult
    mutating func recordFailure(
        _ error: Error, for request: Request, currentContentKey: String?
    ) -> Bool {
        guard !(error is CancellationError),
              current == request,
              request.contentKey == currentContentKey else { return false }
        failure = request
        return true
    }

    mutating func acknowledge(_ request: Request) {
        guard failure == request else { return }
        failure = nil
    }

    mutating func retire() {
        current = nil
        failure = nil
    }
}

public struct ReaderBookmarkFeedback {
    public let identity: ReaderBookmarkIdentity
    public let url: URL
    public let saved: Bool
    public let restore: @MainActor () async throws -> Void
}

private struct ReaderBookmarkFeedbackKey: EnvironmentKey {
    static let defaultValue: @MainActor (ReaderBookmarkFeedback) -> Void = { _ in }
}

public extension EnvironmentValues {
    var readerBookmarkFeedback: @MainActor (ReaderBookmarkFeedback) -> Void {
        get { self[ReaderBookmarkFeedbackKey.self] }
        set { self[ReaderBookmarkFeedbackKey.self] = newValue }
    }
}

public struct BookmarkButton<C: ReaderContentProtocol>: View {
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    let iconOnly: Bool
    var readerContent: C
    var hiddenIfUnbookmarked = false
    
    @Environment(\.isEnabled) private var isEnabled
    @State private var actionPresentation = BookmarkActionPresentation()
    @ObservedObject private var bookmarkStatusCache = BookmarkStatusCache.shared
    @Environment(\.readerBookmarkFeedback) private var feedback
    
    private var showBookmarkExists: Bool {
        return isEnabled && bookmarkStatusCache.isBookmarked(readerContent)
    }

    private var actionContentKey: String? {
        guard isEnabled, !readerContent.isInvalidated else { return nil }
        return readerContent.compoundKey
    }
    
    public var body: some View {
        let presentedFailure = actionPresentation.failure
        let presentsFailure = Binding(
            get: {
                guard let presentedFailure else { return false }
                return actionPresentation.failure == presentedFailure
                    && presentedFailure.contentKey == actionContentKey
            },
            set: { isPresented in
                if !isPresented, let presentedFailure {
                    actionPresentation.acknowledge(presentedFailure)
                }
            }
        )
        Button {
            guard let actionContentKey else { return }
            let request = actionPresentation.begin(contentKey: actionContentKey)
            Task { @MainActor in
                guard !readerContent.isInvalidated else { return }
                do {
                    // Realm observation owns the label, including when a later
                    // toggle changes the status during the history follow-up.
                    let identity = ReaderBookmarkIdentity(readerContent)
                    let url = readerContent.url
                    let mutation = try await readerContent.toggleReaderBookmark()
                    guard try await mutation.isCurrent() else { return }
                    feedback(ReaderBookmarkFeedback(identity: identity, url: url, saved: mutation.saved) {
                        try await mutation.undoRemoval()
                    })
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    actionPresentation.recordFailure(
                        error, for: request, currentContentKey: self.actionContentKey
                    )
                }
            }
        } label: {
            BookmarkMenuLabel(isBookmarked: showBookmarkExists)
            //                .padding(.horizontal, 4)
            //                .padding(.vertical, 2)
                .background(.secondary.opacity(0.000000001)) // clickability
                .frame(width: width, height: height)
        }
        //        .buttonStyle(.borderless)
        //        .buttonStyle(.plain)
        .modifier {
            if iconOnly {
                $0.labelStyle(.iconOnly)
            } else { $0 }
        }
        .accessibilityIdentifier("ReaderBookmark.Toggle")
        .opacity(hiddenIfUnbookmarked ? (showBookmarkExists ? 1 : 0) : 1)
        .allowsHitTesting(hiddenIfUnbookmarked ? showBookmarkExists : true)
        .alert("Couldn’t Finish Updating Save for Later", isPresented: presentsFailure) {
            Button("OK") {
                if let presentedFailure { actionPresentation.acknowledge(presentedFailure) }
            }
        } message: {
            Text("Check whether this page is saved before changing its bookmark again.")
        }
        .onChange(of: actionContentKey) { _ in actionPresentation.retire() }
        .onDisappear { actionPresentation.retire() }
        .task(id: ReaderContentLoader.bookmarkRealmConfigurationGeneration) { @MainActor in
            bookmarkStatusCache.startIfNeeded()
        }
    }
    
    public init(width: CGFloat? = nil, height: CGFloat? = nil, iconOnly: Bool, readerContent: C, hiddenIfUnbookmarked: Bool = false) {
        self.width = width
        self.height = height
        self.iconOnly = iconOnly
        self.readerContent = readerContent
        self.hiddenIfUnbookmarked = hiddenIfUnbookmarked
    }
}

public extension ReaderContentProtocol {
    @ViewBuilder func bookmarkButtonView(width: CGFloat? = nil, height: CGFloat? = nil, iconOnly: Bool) -> some View {
        BookmarkButton(width: width, height: height, iconOnly: iconOnly, readerContent: self)
    }
}

public struct CurrentWebViewBookmarkButton: View {
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    
    let iconOnly: Bool
    @EnvironmentObject private var readerContent: ReaderContent
    
    public var body: some View {
        if let content = readerContent.content, !content.isInvalidated {
            AnyView(content.bookmarkButtonView(width: width, height: height, iconOnly: iconOnly))
                .id(content.compoundKey)
                .disabled(readerContent.isReaderProvisionallyNavigating || readerContent.pageURL.isNativeReaderView)
        }
    }
    
    public init(width: CGFloat? = nil, height: CGFloat? = nil, iconOnly: Bool) {
        self.width = width
        self.height = height
        self.iconOnly = iconOnly
    }
}
