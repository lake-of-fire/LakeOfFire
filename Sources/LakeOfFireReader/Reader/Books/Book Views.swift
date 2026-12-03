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

struct BookListRow: View {
    let publication: Publication
    let selectionOwner: BookLibraryViewModel
    var onSelected: (@MainActor (Bool, BookLibraryViewModel.OpenSelection) async -> Void)? = nil
    var onNavigateToReader: (() -> Void)? = nil

    @State private var downloadable: Downloadable?

    var body: some View {
        let download = BookDownloadIdentity(
            url: publication.downloadURL, name: publication.title, mediaType: publication.downloadMediaType
        )
        Group {
            if let downloadable {
                DownloadableBookListRow(
                    publication: publication,
                    selectionOwner: selectionOwner,
                    onSelected: onSelected,
                    onNavigateToReader: onNavigateToReader,
                    downloadable: downloadable
                )
            } else {
                StaticBookListRow(
                    publication: publication,
                    onNavigateToReader: onNavigateToReader
                )
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .listRowInsets(.init())
        .listRowBackground(Color.clear)
        .listRowSeparatorIfAvailable(.hidden)
        .task(id: download) { @MainActor in
            guard !Task.isCancelled else { return }
            downloadable = nil
            guard let url = download.url else { return }
            let result = try? await ReaderFileManager.shared.downloadable(
                url: url, name: download.name, mediaType: download.mediaType
            )
            guard !Task.isCancelled else { return }
            downloadable = result
        }
    }
}

fileprivate struct StaticBookListRow: View {
    let publication: Publication

    @EnvironmentObject private var readerFileManager: ReaderFileManager
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerModeViewModel: ReaderModeViewModel
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @State private var recoveryMessage: String?
    let onNavigateToReader: (() -> Void)?

    var body: some View {
        BookListRowContent(
            imageURL: publication.coverURL,
            title: publication.title,
            author: publication.author,
            publicationDate: publication.publicationDate,
            summary: publication.summary,
            hasContentAudio: publication.hasContentAudio,
            onTopTap: nil
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Button("Open", action: openInstalledCopy)
                    .accessibilityIdentifier("BookLibrary.Open.\(publication.title)")
                    .font(.caption)
                    .textCase(.uppercase)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                if let recoveryMessage {
                    Text(recoveryMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("BookLibrary.Open.Error.\(publication.title)")
                }
            }
        }
        .contentShape(Rectangle())
    }

    private func openInstalledCopy() {
        guard let files = readerFileManager.files(ofTypes: [.epub, .epubZip]) else {
            recoveryMessage = "Your Books library is still loading. Try Open again in a moment."
            return
        }
        let matches = files.filter {
            BookLibraryLocalCopyMatcher.matches(
                publicationTitle: publication.title,
                contentTitle: $0.title,
                filename: $0.url.lastPathComponent
            )
        }
        guard matches.count == 1, let file = matches.first else {
            recoveryMessage = matches.isEmpty
                ? "This book isn't available in your library. Add its EPUB file, then try again."
                : "More than one local copy matches this title. Rename one copy in My Books, then try again."
            return
        }

        Task { @MainActor in
            do {
                try await navigator.openReaderContentSelection(
                    file,
                    currentPageURL: readerContent.pageURL,
                    readerModeViewModel: readerModeViewModel,
                    source: "BookLibraryView.openInstalledEditorPick"
                )
                onNavigateToReader?()
                recoveryMessage = nil
            } catch {
                recoveryMessage = "Couldn't open \(publication.title). "
                    + (ReaderFileOperationMessageMapper.openMessage(for: error)
                       ?? error.localizedDescription)
            }
        }
    }
}

enum BookLibraryLocalCopyMatcher {
    static func matches(publicationTitle: String, contentTitle: String, filename: String) -> Bool {
        let title = publicationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }
        let contentTitle = contentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !contentTitle.isEmpty {
            return contentTitle.caseInsensitiveCompare(title) == .orderedSame
        }
        let filenameTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return filenameTitle.caseInsensitiveCompare(title) == .orderedSame
    }
}

fileprivate struct DownloadableBookListRow: View {
    let publication: Publication
    let selectionOwner: BookLibraryViewModel
    let onSelected: (@MainActor (Bool, BookLibraryViewModel.OpenSelection) async -> Void)?
    let onNavigateToReader: (() -> Void)?
    @ObservedObject var downloadable: Downloadable

    @State private var wasDownloaded = false
    @AppStorage("errorMessage") private var errorMessage = ""
    @ObservedObject private var downloadController = DownloadController.shared
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerModeViewModel: ReaderModeViewModel
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator

    var body: some View {
        BookListRowContent(
            imageURL: publication.coverURL,
            title: publication.title,
            author: publication.author,
            publicationDate: publication.publicationDate,
            summary: publication.summary,
            hasContentAudio: publication.hasContentAudio,
            onTopTap: topTap
        ) {
            HStack(spacing: 8) {
                HidingDownloadButton(
                    downloadable: downloadable,
                    downloadText: "Get",
                    downloadedText: "In Library"
                ) { _ in
                    buttonPress()
                }
                .accessibilityIdentifier("BookLibrary.Download.\(publication.title)")
                .font(.caption)
                .textCase(.uppercase)
                .foregroundStyle(.primary)
                .modifier {
                    if #available(macOS 13, iOS 16, *) {
                        $0.fontWeight(.bold)
                    } else {
                        $0
                    }
                }

                if wasDownloaded {
                    Button("Open", action: topTap)
                        .accessibilityIdentifier("BookLibrary.Open.\(publication.title)")
                        .font(.caption)
                        .textCase(.uppercase)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .modifier {
                            if #available(macOS 13, iOS 16, *) {
                                $0.fontWeight(.bold)
                            } else {
                                $0
                            }
                        }
                }
            }
        }
        .contentShape(Rectangle())
        .task { @MainActor in
            await refreshDownloadable()
        }
        .onChange(of: downloadable.isFinishedDownloading) { _ in
            Task { @MainActor in
                await refreshDownloadable()
            }
        }
    }

    private func buttonPress() {
        selectionOwner.startOpenSelection { selection in
            await performButtonPress(selection: selection)
        }
    }

    @MainActor
    private func performButtonPress(
        selection: BookLibraryViewModel.OpenSelection
    ) async {
            let wasAlreadyDownloaded = await ReaderFileManager.isDownloadReadyForImport(downloadable)
            guard selectionOwner.isCurrentOpenSelection(selection) else {
                return
            }
            if !wasAlreadyDownloaded {
                await downloadController.ensureDownloaded([downloadable])
            }
            guard selectionOwner.isCurrentOpenSelection(selection) else {
                return
            }
            let importOutcome = await BookDownloadImportAttempt.perform(
                importing: downloadable.localDestination
            ) {
                try await ReaderFileManager.shared.ensureImported(
                    downloadable: downloadable
                )
            }
            guard selectionOwner.isCurrentOpenSelection(selection) else {
                return
            }
            if let message = importOutcome.userFacingMessage {
                errorMessage = message
            }
            guard importOutcome.shouldContinueSelection else { return }
            await onSelected?(wasAlreadyDownloaded, selection)
    }

    @MainActor
    private func refreshDownloadable() async {
        if await ReaderFileManager.isDownloadReadyForImport(downloadable) && !wasDownloaded {
            let importOutcome = await BookDownloadImportAttempt.perform(
                importing: downloadable.localDestination
            ) {
                try await ReaderFileManager.shared.ensureImported(
                    downloadable: downloadable
                )
            }
            if let message = importOutcome.userFacingMessage {
                errorMessage = message
            }
            wasDownloaded = importOutcome.shouldMarkDownloaded
        }
    }

    private func topTap() {
        selectionOwner.startOpenSelection { selection in
            let alreadyDownloaded = await ReaderFileManager.isDownloadReadyForImport(downloadable)
            guard selectionOwner.isCurrentOpenSelection(selection) else {
                return
            }
            if alreadyDownloaded {
                do {
                    try await BookLibraryViewModel.openDownloaded(
                        publication: publication,
                        readerFileManager: ReaderFileManager.shared,
                        readerContent: readerContent,
                        navigator: navigator,
                        readerModeViewModel: readerModeViewModel,
                        shouldOpen: {
                            selectionOwner.isCurrentOpenSelection(selection)
                        },
                        onNavigateToReader: onNavigateToReader
                    )
                } catch {
                    guard selectionOwner.isCurrentOpenSelection(selection)
                    else { return }
                    if let message = BookDownloadOpenFailurePresentation.message(
                        for: error,
                        title: publication.title
                    ) {
                        errorMessage = message
                    }
                    print("Failed to open downloaded book: \(error)")
                }
            } else {
                await performButtonPress(selection: selection)
            }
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
