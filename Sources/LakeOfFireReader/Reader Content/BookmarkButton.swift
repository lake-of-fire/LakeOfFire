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

let bookmarksQueue = DispatchQueue(label: "BookmarksQueue")

@MainActor
public final class BookmarkStatusCache: ObservableObject {
    public static let shared = BookmarkStatusCache()

    @Published private var bookmarks: Set<ReaderBookmarkIdentity> = []

    @RealmBackgroundActor private var cancellables = Set<AnyCancellable>()
    private var activeRealmCacheKey: String?
    private var observationTask: Task<Void, Never>?

    init() { }

    public func startIfNeeded() {
        let configuration = ReaderContentLoader.bookmarkRealmConfiguration
        let cacheKey = RealmBackgroundActor.shared.realmCacheKey(for: configuration)
        guard activeRealmCacheKey != cacheKey || observationTask == nil else { return }
        if activeRealmCacheKey != cacheKey {
            bookmarks = []
        }
        activeRealmCacheKey = cacheKey
        observationTask?.cancel()
        let cancelPrevious = Task { @RealmBackgroundActor [weak self] in
            self?.cancellables.removeAll()
        }
        observationTask = Task { @RealmBackgroundActor [weak self] in
            _ = await cancelPrevious.value
            guard let self, !Task.isCancelled else { return }
            do {
                let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: configuration,
                    storageAdmission: admission
                )
                try Task.checkCancellation()
                self.cancellables.removeAll()
                realm.objects(Bookmark.self)
                    .collectionPublisher
                    .subscribe(on: bookmarksQueue)
                    .dropFirst()
                    .map { @Sendable _ in }
                    .debounceLeadingTrailing(for: .seconds(0.2), scheduler: bookmarksQueue)
                    .receive(on: bookmarksQueue)
                    .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                        Task { @RealmBackgroundActor [weak self] in
                            guard let self else { return }
                            guard admission.matchesCurrentStorageIdentity({
                                RealmBackgroundActor.shared.realmCacheKey(for: configuration)
                            }),
                            RealmBackgroundActor.shared.realmCacheKey(
                                for: ReaderContentLoader.bookmarkRealmConfiguration
                            ) == cacheKey else {
                                await MainActor.run { [weak self] in
                                    self?.startIfNeeded()
                                }
                                return
                            }
                            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                                for: configuration,
                                storageAdmission: admission
                            )
                            await self.refresh(from: realm, expectedCacheKey: cacheKey)
                        }
                    })
                    .store(in: &cancellables)
                await self.refresh(from: realm, expectedCacheKey: cacheKey)
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activeRealmCacheKey == cacheKey else { return }
                    self.activeRealmCacheKey = nil
                    self.observationTask = nil
                }
                print(error)
            }
        }
    }

    @RealmBackgroundActor
    private func refresh(from realm: Realm, expectedCacheKey: String) async {
        // Notifications arrive on bookmarksQueue. Advance the actor's cached
        // Realm before deriving identities, including edits to a snippet body.
        realm.refresh()
        let keys = Set(realm.objects(Bookmark.self).where { !$0.isDeleted }.map { ReaderBookmarkIdentity($0) })
        await MainActor.run { [weak self] in
            guard let self, self.activeRealmCacheKey == expectedCacheKey, bookmarks != keys else { return }
            bookmarks = keys
        }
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

public struct BookmarkButton<C: ReaderContentProtocol>: View {
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    let iconOnly: Bool
    var readerContent: C
    var hiddenIfUnbookmarked = false
    
    @Environment(\.isEnabled) private var isEnabled
    
    @ObservedObject private var bookmarkStatusCache = BookmarkStatusCache.shared
    @State private var bookmarkError: String?
    
    private var showBookmarkExists: Bool {
        return isEnabled && bookmarkStatusCache.isBookmarked(readerContent)
    }
    
    public var body: some View {
        Button {
            Task { @MainActor in
                guard !readerContent.isInvalidated else { return }
                // The result describes this transaction; a later toggle may
                // already have changed it while follow-up history work awaited.
                // Realm observation publishes the current canonical status.
                do {
                    _ = try await readerContent.toggleBookmark(realmConfiguration: ReaderContentLoader.bookmarkRealmConfiguration)
                } catch is CancellationError {
                    return
                } catch {
                    bookmarkError = error.localizedDescription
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
        .alert("Couldn’t Update Bookmark", isPresented: Binding(
            get: { bookmarkError != nil },
            set: { if !$0 { bookmarkError = nil } }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(bookmarkError ?? "")
        }
        .opacity(hiddenIfUnbookmarked ? (showBookmarkExists ? 1 : 0) : 1)
        .allowsHitTesting(hiddenIfUnbookmarked ? showBookmarkExists : true)
        .task(id: RealmBackgroundActor.shared.realmCacheKey(for: ReaderContentLoader.bookmarkRealmConfiguration)) { @MainActor in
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
        if let content = readerContent.content {
            AnyView(content.bookmarkButtonView(width: width, height: height, iconOnly: iconOnly))
                .disabled(readerContent.isReaderProvisionallyNavigating || readerContent.pageURL.isNativeReaderView)
        }
    }
    
    public init(width: CGFloat? = nil, height: CGFloat? = nil, iconOnly: Bool) {
        self.width = width
        self.height = height
        self.iconOnly = iconOnly
    }
}
