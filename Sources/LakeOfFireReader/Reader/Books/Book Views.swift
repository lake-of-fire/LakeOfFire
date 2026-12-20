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

struct BookLibraryLocalCopies {
    private struct Copy {
        let file: ContentFile
        let title: String
        let author: String
        let stem: String
        let source: String?
    }

    private var byTitle: [String: [Copy]] = [:]
    private var byFilename: [[UInt8]: [Copy]] = [:]
    private var bySource: [String: [Copy]] = [:]
    private let titlesWithDifferentAuthors: Set<String>

    @MainActor
    init(_ files: [ContentFile], publications: [Publication] = []) {
        let publicationsByTitle = Dictionary(grouping: publications) { Self.normalized($0.title) }
        titlesWithDifferentAuthors = Set(publicationsByTitle.compactMap { title, editions in
            Set(editions.map { Self.normalized($0.author) }).count > 1 ? title : nil
        })

        for file in files where !file.isInvalidated && !file.isDeleted {
            guard !ReaderFileManager.isManagedDownloadReaderFileURL(file.url) else { continue }
            let filename = file.url.lastPathComponent
            let copy = Copy(
                file: file,
                title: Self.normalized(file.title),
                author: Self.normalized(file.author),
                stem: Self.normalized(file.url.deletingPathExtension().lastPathComponent),
                source: file.sourceDownloadURL.map(ReaderFileManager.downloadIdentity(for:))
            )
            byTitle[copy.title.isEmpty ? copy.stem : copy.title, default: []].append(copy)
            byFilename[Array(filename.utf8), default: []].append(copy)
            if let source = copy.source { bySource[source, default: []].append(copy) }
        }
    }

    @MainActor
    func matching(_ publication: Publication) -> ContentFile? {
        let source = publication.downloadURL.map(ReaderFileManager.downloadIdentity(for:))
        if let source, let candidates = bySource[source] {
            return uniqueFile(candidates)
        }

        let title = Self.normalized(publication.title)
        guard !title.isEmpty else { return nil }
        let author = Self.normalized(publication.author)
        let needsAuthor = titlesWithDifferentAuthors.contains(title)
        func compatible(_ copy: Copy) -> Bool {
            (source == nil || copy.source == nil)
                && (author.isEmpty || copy.author.isEmpty || author == copy.author)
        }
        func hasMatchingAuthor(_ copy: Copy) -> Bool {
            !author.isEmpty && author == copy.author
        }

        if let url = publication.downloadURL, url.lastPathComponent.lowercased().hasSuffix(".epub"),
           let candidates = byFilename[Array(url.lastPathComponent.utf8)] {
            let qualifiedStem = "\(title) - \(author)"
            let filenameMatches = candidates.filter { copy in
                let hasQualifiedName = !author.isEmpty && copy.stem == qualifiedStem
                guard compatible(copy), !needsAuthor || hasMatchingAuthor(copy) || hasQualifiedName else {
                    return false
                }
                return copy.title == title || (
                    (copy.stem == title || hasQualifiedName) && (copy.title.isEmpty || copy.title == copy.stem)
                )
            }
            if !filenameMatches.isEmpty { return uniqueFile(filenameMatches) }
        }

        return uniqueFile((byTitle[title] ?? []).filter { copy in
            compatible(copy) && (!needsAuthor || hasMatchingAuthor(copy))
        })
    }

    private func uniqueFile(_ candidates: [Copy]) -> ContentFile? {
        candidates.count == 1 ? candidates.first?.file : nil
    }

    private static func normalized(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum BookLibraryRowAction {
    case downloading
    case openDownloaded
    case openLocal(ContentFile)
    case get
    case unavailable

    static func resolve(
        publication: Publication,
        localFile: ContentFile?,
        downloadIsActive: Bool = false,
        downloadIsReady: Bool
    ) -> Self {
        if downloadIsActive { return .downloading }
        if downloadIsReady { return .openDownloaded }
        if let localFile { return .openLocal(localFile) }
        return publication.downloadURL == nil ? .unavailable : .get
    }
}

struct BookListRow: View {
    let publication: Publication
    let selectionOwner: BookLibraryViewModel
    let localFile: ContentFile?
    let localInventoryIsLoaded: Bool
    let onNavigateToReader: (() -> Void)?

    @EnvironmentObject private var readerFileManager: ReaderFileManager
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerModeViewModel: ReaderModeViewModel
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @ObservedObject private var downloadController = DownloadController.shared
    @ScaledMetric(relativeTo: .caption) private var downloadProgressSize: CGFloat = 20
    @State private var descriptor: Downloadable?
    @State private var verifiedDownload: Downloadable?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let download = currentDownload {
                BookListDownloadStatus(downloadable: download, refresh: refreshDownloadable) {
                    rowContent(download: download)
                }
            } else {
                rowContent(download: nil)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .listRowInsets(.init())
        .listRowBackground(Color.clear)
        .listRowSeparatorIfAvailable(.hidden)
        .task { @MainActor in
            guard descriptor == nil else { return }
            let result = try? await resolveDownload()
            guard !Task.isCancelled, descriptor == nil else { return }
            descriptor = result
        }
    }

    @MainActor private var currentDownload: Downloadable? {
        guard let descriptor else { return nil }
        return ReaderFileManager.currentDownload(descriptor)
    }

    @MainActor
    private func rowContent(download: Downloadable?) -> some View {
        let action = BookLibraryRowAction.resolve(
            publication: publication, localFile: localFile,
            downloadIsActive: download?.isActive == true,
            downloadIsReady: download?.isFailed == false && verifiedDownload === download
        )
        return BookListRowContent(
            imageURL: publication.coverURL,
            title: publication.title,
            author: publication.author,
            publicationDate: publication.publicationDate,
            summary: publication.summary,
            hasContentAudio: publication.hasContentAudio,
            onTopTap: topAction(for: action)
        ) {
            VStack(alignment: .trailing, spacing: 6) {
                actionButton(for: action, download: download)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("BookLibrary.Open.Error.\(publication.title)")
                }
            }
        }
    }

    @MainActor
    private func topAction(for action: BookLibraryRowAction) -> (() -> Void)? {
        switch action {
        case .unavailable, .downloading: nil
        case .openDownloaded, .openLocal, .get: { select(action) }
        }
    }

    @MainActor @ViewBuilder
    private func actionButton(for action: BookLibraryRowAction, download: Downloadable?) -> some View {
        switch action {
        case .downloading:
            if let download {
                DownloadProgressView(
                    size: downloadProgressSize, downloadable: download, downloadURLs: .constant([])
                )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Button("Cancel", role: .cancel) {
                    selectionOwner.cancelOpenSelection(for: publication)
                    Task { await downloadController.cancelInProgressDownload(download) }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel download of \(publication.title)")
                .accessibilityIdentifier("BookLibrary.Download.Cancel.\(publication.title)")
            }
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
            if localInventoryIsLoaded {
                Text("Unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @MainActor
    private func select(_ action: BookLibraryRowAction) {
        guard currentDownload?.isActive != true else { return }
        selectionOwner.startOpenSelection(for: publication) { selection in
            errorMessage = nil
            let isCurrent = { @MainActor in selectionOwner.isCurrentOpenSelection(selection) }
            do {
                switch action {
                case .openDownloaded:
                    guard let download = currentDownload else { throw BookSelectionError.downloadUnavailable }
                    try await BookLibraryViewModel.openDownloaded(
                        download: download,
                        readerFileManager: readerFileManager,
                        readerContent: readerContent,
                        navigator: navigator,
                        readerModeViewModel: readerModeViewModel,
                        shouldOpen: isCurrent,
                        onNavigateToReader: onNavigateToReader
                    )
                case let .openLocal(previousFile):
                    guard !previousFile.isInvalidated, !previousFile.isDeleted,
                          let file = selectionOwner.localCopies(in: readerFileManager)?.matching(publication),
                          file.url == previousFile.url else { throw BookSelectionError.libraryCopyUnavailable }
                    let fileURL = file.url
                    let canOpen = { @MainActor in
                        isCurrent() && !file.isInvalidated && !file.isDeleted && file.url == fileURL
                    }
                    switch ReaderContentSelectionOpenAction.resolve(
                        contentURL: fileURL, currentPageURL: readerContent.pageURL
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
                case .downloading, .unavailable:
                    return
                }
            } catch is CancellationError {
            } catch {
                guard isCurrent() else { return }
                if let error = error as? BookSelectionError, error == .downloadUnavailable {
                    verifiedDownload = nil
                }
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
        guard !download.isActive else {
            if currentDownload === download { verifiedDownload = nil }
            return
        }
        let ready = download.isFailed ? false : await ReaderFileManager.isDownloadReadyForImport(download)
        guard !Task.isCancelled, currentDownload === download, !download.isActive else { return }
        verifiedDownload = ready ? download : nil

        // When a transfer fails, a verified copy on the other drive can still open.
        guard download.isFailed, let replacement = try? await resolveDownload() else { return }
        let candidate = ReaderFileManager.currentDownload(replacement)
        guard await Self.isVerifiedDownloadReplacement(candidate, for: download),
              !Task.isCancelled, currentDownload === download, download.isFailed, !download.isActive,
              ReaderFileManager.currentDownload(replacement) === candidate,
              !candidate.isActive, !candidate.isFailed else { return }
        descriptor = replacement
        verifiedDownload = candidate
        errorMessage = nil
    }

    @MainActor
    static func isVerifiedDownloadReplacement(_ candidate: Downloadable, for failed: Downloadable) async -> Bool {
        guard candidate.id != failed.id, !candidate.isActive,
              candidate.url.absoluteString == failed.url.absoluteString,
              candidate.executionConfigurationSignature == failed.executionConfigurationSignature else { return false }
        return await ReaderFileManager.isDownloadReadyForImport(candidate)
    }

    @MainActor
    private func getBook(isCurrent: @MainActor () -> Bool) async throws {
        let resolved: Downloadable?
        if let descriptor {
            resolved = descriptor
        } else {
            resolved = try await resolveDownload()
        }
        guard isCurrent() else { return }
        guard let resolved else {
            errorMessage = "Book storage is unavailable. Try again in a moment."
            return
        }

        descriptor = resolved
        guard let candidate = currentDownload, !candidate.isActive else { return }
        let result = await BookDownloadImportAttempt.perform(importing: candidate.localDestination) {
            if let installed = try await readerFileManager.ensureImported(downloadable: candidate) {
                return installed
            }
            guard isCurrent() else { throw CancellationError() }
            await downloadController.ensureDownloaded(download: candidate)
            guard isCurrent() else { throw CancellationError() }
            return try await readerFileManager.ensureImported(downloadable: candidate)
        }
        guard isCurrent(), let download = currentDownload, candidate.id == download.id else { return }
        errorMessage = result.userFacingMessage
        verifiedDownload = result.shouldMarkDownloaded ? download : nil
    }
}

fileprivate struct BookListDownloadStatus<Content: View>: View {
    private struct Status: Equatable {
        let download: ObjectIdentifier
        let isActive: Bool
        let isFailed: Bool
        let isFinished: Bool
    }

    @ObservedObject var downloadable: Downloadable
    let refresh: @MainActor (Downloadable) async -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .task(id: Status(
                download: ObjectIdentifier(downloadable),
                isActive: downloadable.isActive,
                isFailed: downloadable.isFailed,
                isFinished: downloadable.isFinishedProcessing
            )) {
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

            Spacer(minLength: 12)
            trailing()
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())

        if let onTopTap {
            Button(action: onTopTap) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("BookLibrary.Row.\(title)")
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        } else {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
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
