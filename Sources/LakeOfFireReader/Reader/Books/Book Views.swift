import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUtilities
import SwiftUIDownloads
import LakeImage
import LakeKit
import Pow
import SwiftUIWebView
import ExpandableText

struct BookThumbnail: View {
    let imageURL: URL
    var limitWidth: Bool = true

    @ScaledMetric(relativeTo: .headline) var scaledImageWidth: CGFloat = 100
    @ScaledMetric(relativeTo: .headline) var cellHeight: CGFloat = 140

    var body: some View {
        let resolvedMaxWidth = limitWidth ? scaledImageWidth : nil
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ReaderImage(
                imageURL,
                contentMode: .fit,
                thumbnailSize: resolvedMaxWidth.map {
                    CGSize(width: $0, height: cellHeight)
                },
                maxWidth: resolvedMaxWidth,
                maxHeight: cellHeight,
                cornerRadius: scaledImageWidth / 28
            )
        }
    }
}

struct HorizontalBooks: View {
    let publications: [Publication]
    let isDownloadable: Bool
    var onSelected: ((Publication, Bool) -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(publications) { publication in
                    BookGridCell(
                        imageURL: publication.coverURL,
                        title: publication.title,
                        author: publication.author,
                        publicationDate: publication.publicationDate,
                        downloadURL: isDownloadable ? publication.downloadURL : nil,
                        downloadMediaType: publication.downloadMediaType
                    ) { wasAlreadyDownloaded in
                        onSelected?(publication, wasAlreadyDownloaded)
                    }
                }
            }
            .modifier {
                if #available(macOS 14, iOS 17, *) {
                    $0.scrollTargetLayout()
                } else {
                    $0
                }
            }
        }
        .modifier {
            if #available(macOS 14, iOS 17, *) {
                $0.scrollTargetBehavior(.viewAligned)
            } else {
                $0
            }
        }
    }
}

enum BookLibraryRowAction {
    case openDownloaded
    case openLocal(ContentFile)
    case get
    case unavailable

    @MainActor
    static func resolve(publication: Publication, localFiles: [ContentFile], downloadIsReady: Bool) -> Self {
        if downloadIsReady { return .openDownloaded }

        let matches = localFiles.filter {
            !$0.isInvalidated && !$0.isDeleted && matchesLocalCopy($0, publication: publication)
        }
        if matches.count == 1, let file = matches.first { return .openLocal(file) }
        return publication.downloadURL == nil ? .unavailable : .get
    }

    @MainActor
    private static func matchesLocalCopy(_ file: ContentFile, publication: Publication) -> Bool {
        let title = normalized(publication.title)
        guard !title.isEmpty else { return false }

        let author = normalized(publication.author)
        let localTitle = normalized(file.title)
        let localAuthor = normalized(file.author)
        if !author.isEmpty && !localAuthor.isEmpty && author != localAuthor { return false }

        let filename = file.url.lastPathComponent
        let stem = normalized(file.url.deletingPathExtension().lastPathComponent)
        if let acquisitionURL = publication.downloadURL,
           acquisitionURL.lastPathComponent.lowercased().hasSuffix(".epub"),
           filename.utf8.elementsEqual(acquisitionURL.lastPathComponent.utf8),
           localTitle.isEmpty || localTitle == title || localTitle == stem {
            return true
        }

        let matchesTitle = localTitle.isEmpty ? stem == title : localTitle == title
        // A missing author in EPUB metadata should not hide an otherwise exact
        // title match. If another local copy has the same title, the row stays
        // ambiguous and does not offer Open.
        return matchesTitle && (author.isEmpty || localAuthor.isEmpty || author == localAuthor)
    }

    private static func normalized(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct BookListRow: View {
    let publication: Publication
    let selectionOwner: BookLibraryViewModel
    let localFiles: [ContentFile]?
    let onNavigateToReader: (() -> Void)?

    @EnvironmentObject private var readerFileManager: ReaderFileManager
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerModeViewModel: ReaderModeViewModel
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @State private var downloadable: Downloadable?
    @State private var downloadIsReady = false
    @State private var errorMessage: String?

    var body: some View {
        let download = BookDownloadIdentity(
            url: publication.downloadURL, name: publication.title, mediaType: publication.downloadMediaType
        )
        let action = rowAction
        BookListRowContent(
            imageURL: publication.coverURL,
            title: publication.title,
            author: publication.author,
            publicationDate: publication.publicationDate,
            summary: publication.summary,
            hasContentAudio: publication.hasContentAudio,
            onTopTap: topAction(for: action)
        ) {
            VStack(alignment: .trailing, spacing: 6) {
                if let downloadable {
                    BookListDownloadStatus(downloadable: downloadable, refresh: refreshDownloadable) { isActive in
                        if case .get = action, isActive {
                            HidingDownloadButton(downloadable: downloadable, downloadText: "Get")
                                .accessibilityIdentifier("BookLibrary.Download.\(publication.title)")
                        } else {
                            actionButton(for: action)
                        }
                    }
                } else {
                    actionButton(for: action)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("BookLibrary.Open.Error.\(publication.title)")
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .listRowInsets(.init())
        .listRowBackground(Color.clear)
        .listRowSeparatorIfAvailable(.hidden)
        .task(id: download) { @MainActor in
            guard !Task.isCancelled else { return }
            downloadIsReady = false
            downloadable = nil
            let result = try? await resolveDownload()
            guard !Task.isCancelled, downloadable == nil else { return }
            downloadable = result
        }
    }

    @MainActor private var rowAction: BookLibraryRowAction {
        BookLibraryRowAction.resolve(
            publication: publication, localFiles: localFiles ?? [], downloadIsReady: downloadIsReady
        )
    }

    private func topAction(for action: BookLibraryRowAction) -> (() -> Void)? {
        if case .unavailable = action { return nil }
        return { select(action) }
    }

    @ViewBuilder
    private func actionButton(for action: BookLibraryRowAction) -> some View {
        switch action {
        case .openDownloaded, .openLocal:
            Button("Open") { select(action) }
                .accessibilityIdentifier("BookLibrary.Open.\(publication.title)")
                .font(.caption)
                .textCase(.uppercase)
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .get:
            Button("Get") { select(action) }
                .accessibilityIdentifier("BookLibrary.Download.\(publication.title)")
                .font(.caption)
                .textCase(.uppercase)
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .unavailable:
            if localFiles != nil {
                Text("Unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @MainActor
    private func select(_ action: BookLibraryRowAction) {
        if case .get = action, downloadable?.isActive == true { return }
        selectionOwner.startOpenSelection { selection in
            errorMessage = nil
            let isCurrent = { @MainActor in selectionOwner.isCurrentOpenSelection(selection) }
            do {
                switch action {
                case .openDownloaded:
                    guard let downloadable else { return }
                    guard await ReaderFileManager.isDownloadReadyForImport(downloadable) else {
                        if isCurrent() { downloadIsReady = false }
                        return
                    }
                    guard isCurrent() else { return }
                    try await BookLibraryViewModel.openDownloaded(
                        publication: publication,
                        readerFileManager: readerFileManager,
                        readerContent: readerContent,
                        navigator: navigator,
                        readerModeViewModel: readerModeViewModel,
                        shouldOpen: isCurrent,
                        onNavigateToReader: onNavigateToReader
                    )
                case let .openLocal(file):
                    let canOpen = { @MainActor in isCurrent() && !file.isInvalidated && !file.isDeleted }
                    guard canOpen() else { return }
                    switch ReaderContentSelectionOpenAction.resolve(
                        contentURL: file.url, currentPageURL: readerContent.pageURL
                    ) {
                    case .recordHistoryVisit:
                        try await ReaderContentLoader.recordHistoryVisit(
                            for: file, source: "BookLibraryView.openInstalledEditorPick.alreadyLoaded"
                        )
                    case .navigate:
                        try await navigator.load(
                            content: file, readerFileManager: readerFileManager,
                            readerModeViewModel: readerModeViewModel, shouldLoad: canOpen
                        )
                    }
                    guard canOpen() else { return }
                    onNavigateToReader?()
                case .get:
                    try await getBook(isCurrent: isCurrent)
                case .unavailable:
                    return
                }
            } catch is CancellationError {
            } catch {
                guard isCurrent() else { return }
                errorMessage = BookDownloadOpenFailurePresentation.message(for: error, title: publication.title)
            }
        }
    }

    @MainActor
    private func resolveDownload() async throws -> Downloadable? {
        guard let url = publication.downloadURL else { return nil }
        return try await readerFileManager.downloadable(
            url: url, name: publication.title, mediaType: publication.downloadMediaType
        )
    }

    @MainActor
    private func refreshDownloadable(_ download: Downloadable) async {
        let ready = await ReaderFileManager.isDownloadReadyForImport(download)
        guard !Task.isCancelled, downloadable === download else { return }
        downloadIsReady = ready
    }

    @MainActor
    private func getBook(isCurrent: @MainActor () -> Bool) async throws {
        guard downloadable?.isActive != true else { return }
        let candidate: Downloadable?
        if let downloadable {
            candidate = downloadable
        } else {
            candidate = try await resolveDownload()
        }
        guard isCurrent() else { return }
        guard let candidate else {
            errorMessage = "Book storage is unavailable. Try again in a moment."
            return
        }

        downloadable = candidate
        let isReady = await ReaderFileManager.isDownloadReadyForImport(candidate)
        guard isCurrent() else { return }
        if !isReady {
            await DownloadController.shared.ensureDownloaded([candidate])
        }
        guard isCurrent() else { return }
        let result = await BookDownloadImportAttempt.perform(importing: candidate.localDestination) {
            try await readerFileManager.ensureImported(downloadable: candidate)
        }
        guard isCurrent() else { return }
        errorMessage = result.userFacingMessage
        if result.shouldMarkDownloaded { downloadIsReady = true }
    }
}

fileprivate struct BookListDownloadStatus<Content: View>: View {
    @ObservedObject var downloadable: Downloadable
    let refresh: @MainActor (Downloadable) async -> Void
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(downloadable.isActive)
            .task(id: [downloadable.isFinishedDownloading, downloadable.isFailed, downloadable.isActive]) {
                await refresh(downloadable)
            }
    }
}

fileprivate struct BookListRowContent<Trailing: View>: View {
    let imageURL: URL?
    let title: String
    let author: String?
    let publicationDate: Date?
    let summary: String?
    let hasContentAudio: Bool
    let onTopTap: (() -> Void)?
    private let trailing: () -> Trailing

    @ScaledMetric(relativeTo: .title3) private var thumbnailWidth: CGFloat = 68
    private var thumbnailDimension: CGFloat { thumbnailWidth * 1.45 * (2.0 / 3.0) }
    private let cornerRadius: CGFloat = 18

    private var resolvedSummary: String? {
        let trimmed = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    init(
        imageURL: URL?,
        title: String,
        author: String?,
        publicationDate: Date?,
        summary: String?,
        hasContentAudio: Bool = false,
        onTopTap: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.imageURL = imageURL
        self.title = title
        self.author = author
        self.publicationDate = publicationDate
        self.summary = summary
        self.hasContentAudio = hasContentAudio
        self.onTopTap = onTopTap
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            topHalf
            Divider()
                .padding(.horizontal, 14)
            summaryView
                .contentShape(Rectangle())
                .allowsHitTesting(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .modifier {
                    if #available(iOS 15, macOS 14, *) {
                        $0.fill(Color(.tertiarySystemFill))
                    } else {
                        $0.fill(Color(.lightGray))
                    }
                }
        )
    }

    @ViewBuilder
    private var topHalf: some View {
        let content = HStack(alignment: .center, spacing: 12) {
            BookListRowThumbnail(imageURL: imageURL, dimension: thumbnailDimension)
            VStack(alignment: .leading, spacing: 6) {
                if let author, !author.isEmpty {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                if hasContentAudio {
                    HStack(spacing: 6) {
                        Image(systemName: "headphones")
                            .imageScale(.small)
                        Text("Audiobook with Text")
                            .font(.caption)
                            .fontWeight(.semibold)
                    }
                    .foregroundStyle(.secondary)
                }
                if let publicationYearText {
                    Text(publicationYearText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        }

        HStack(spacing: 12) {
            if let onTopTap {
                Button(action: onTopTap) {
                    content.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("BookLibrary.Row.\(title)")
            } else {
                content
            }
            trailing()
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryView: some View {
        Group {
            if let resolvedSummary {
                ExpandableText(LocalizedStringKey(resolvedSummary))
                    .lineLimit(3)
                    .foregroundColor(.secondary)
                    .moreButtonText("MORE")
                    .moreButtonFont(.footnote)
                    .moreButtonForegroundStyle(.primary)
                    .expandAnimation(.easeIn)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
    }

    private var publicationYearText: String? {
        guard let publicationDate else { return nil }
        let components = Calendar.current.dateComponents([.year], from: publicationDate)
        guard let year = components.year else { return nil }
        return String(year)
    }
}

fileprivate struct BookListRowThumbnail: View {
    let imageURL: URL?
    let dimension: CGFloat

    private var coverCornerRadius: CGFloat { max(1, dimension / 28) }

    var body: some View {
        Group {
            if let imageURL {
                BookCoverImageView(imageURL: imageURL, dimension: dimension)
            } else {
                RoundedRectangle(cornerRadius: coverCornerRadius, style: .continuous)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay {
                        Image(systemName: "book.closed")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
            }
        }
        .frame(width: dimension, height: dimension)
    }
}
