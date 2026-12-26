import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import LakeOfFireOPDS
import RealmSwift
import RealmSwiftGaps
import SwiftUIDownloads
import Combine
import UniformTypeIdentifiers
import LakeKit

@MainActor
public class BookLibraryModalsModel: ObservableObject {
    @Published public var showingEbookCatalogs = false
    @Published public var showingAddCatalog = false
    @Published public var isImportingBookFile = false

    public init() { }
}

struct BookLibrarySheetsModifier: ViewModifier {
    let isActive: Bool
    @ObservedObject var bookLibraryModalsModel: BookLibraryModalsModel
    @AppStorage("errorMessage") private var errorMessage = ""

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $bookLibraryModalsModel.showingEbookCatalogs.gatedBy(isActive), onDismiss: {
                bookLibraryModalsModel.showingAddCatalog = false
            }) {
                if #available(iOS 16, macOS 13, *) {
                    BookLibraryCatalogsSheet(bookLibraryModalsModel: bookLibraryModalsModel)
                }
            }
            .background {
                Color.clear
                    .fileImporter(isPresented: $bookLibraryModalsModel.isImportingBookFile, allowedContentTypes: ReaderFileManager.shared.readerContentMimeTypes) { result in
                        Task { @MainActor in
                            switch result {
                            case .success(let url):
                                do {
                                    guard let _ = try await ReaderFileManager.shared.importFile(fileURL: url, fromDownloadURL: nil) else {
                                        if let message = ReaderFileImportPresentation.missingResult(for: url) {
                                            errorMessage = message
                                        }
                                        print("Couldn't import \(url.absoluteString)")
                                        return
                                    }
                                } catch {
                                    if let message = ReaderFileImportPresentation.failure(error, importing: url) {
                                        errorMessage = message
                                    }
                                    print("Couldn't import \(url.absoluteString): \(error)")
                                    return
                                }
                            case .failure(let error):
                                if let message = ReaderFileImportPresentation.failure(error) {
                                    errorMessage = message
                                }
                                print(error)
                            }
                        }
                    }
            }
    }
}

@available(macOS 13.0, iOS 16.0, *)
@MainActor
private struct BookLibraryCatalogsSheet: View {
    @ObservedObject var bookLibraryModalsModel: BookLibraryModalsModel
    var onNavigateToReader: (() -> Void)? = nil
    @StateObject private var viewModel = OPDSCatalogsViewModel()

    var body: some View {
        NavigationStack {
            OPDSCatalogsView(onNavigateToReader: onNavigateToReader)
        }
#if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 340, idealHeight: 420)
#endif
        .sheet(isPresented: $bookLibraryModalsModel.showingAddCatalog) {
            AddCatalogView()
#if os(macOS)
                .frame(minWidth: 380, idealWidth: 420, minHeight: 240, idealHeight: 280)
#endif
        }
        .environmentObject(viewModel)
        .environmentObject(bookLibraryModalsModel)
    }
}

public extension View {
    func bookLibrarySheets(isActive: Bool, bookLibraryModalsModel: BookLibraryModalsModel) -> some View {
        modifier(BookLibrarySheetsModifier(isActive: isActive, bookLibraryModalsModel: bookLibraryModalsModel))
    }
}

fileprivate struct EditorsPicksView: View {
    private struct RowID: Hashable {
        let publication: Publication
        let driveGeneration: UUID
    }

    @ObservedObject var viewModel: BookLibraryViewModel

    @EnvironmentObject private var readerFileManager: ReaderFileManager
    @State private var driveGeneration = UUID()

    var body: some View {
        let localCopies = viewModel.editorsPicks.isEmpty ? nil : viewModel.localCopies(in: readerFileManager)
        Group {
            if let errorMessage = viewModel.errorMessage {
                VStack(alignment: .leading, spacing: 10) {
                    Text(errorMessage)
                        .foregroundColor(.red)
                    Button("Retry") {
                        viewModel.fetchEditorsPicks()
                    }
                }
            } else if !viewModel.editorsPicks.isEmpty {
                ForEach(viewModel.editorsPicks) { publication in
                    BookListRow(
                        publication: publication,
                        selectionOwner: viewModel,
                        localFile: localCopies?.matching(publication),
                        localInventoryIsLoaded: localCopies != nil,
                        onNavigateToReader: viewModel.onNavigateToReader
                    )
                    .id(RowID(publication: publication, driveGeneration: driveGeneration))
                    .accessibilityIdentifier("BookLibrary.EditorsPick.Row.\(publication.title)")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: ReaderFileManager.driveAvailabilityDidChangeNotification, object: readerFileManager
        )) { _ in
            viewModel.cancelOpenSelection()
            driveGeneration = UUID()
        }
        .onDisappear {
            viewModel.cancelOpenSelection()
        }
    }
}

@available(macOS 13.0, iOS 16.0, *)
public struct BookLibraryView: View {
    @ObservedObject private var viewModel: BookLibraryViewModel
    private let showsInlineAddButton: Bool
    private let customMenuOptions: ((ContentFile) -> AnyView)?

    public init(
        viewModel: BookLibraryViewModel,
        showsInlineAddButton: Bool = true,
        customMenuOptions: ((ContentFile) -> AnyView)? = nil
    ) {
        self.viewModel = viewModel
        self.showsInlineAddButton = showsInlineAddButton
        self.customMenuOptions = customMenuOptions
    }
    
    @Environment(\.contentSelection) private var contentSelection

    @EnvironmentObject private var bookLibraryModalsModel: BookLibraryModalsModel
    @EnvironmentObject private var readerFileManager: ReaderFileManager

    @StateObject private var readerContentListViewModel = ReaderContentListViewModel<ContentFile>()
    @StateObject private var catalogModalsModel = BookLibraryModalsModel()
    @State private var catalogNavigationAction: (() -> Void)?
    @AppStorage("BookLibraryView.editorsPicks.isExpanded") private var isEditorsPicksExpanded = true
    @State private var isMyBooksExpanded = true

    private var isMyBooksEmpty: Bool {
        readerContentListViewModel.hasLoadedBefore && readerContentListViewModel.filteredContents.isEmpty
    }

    private var localContentSelection: Binding<String?> {
        viewModel.localContentSelectionBinding(contentSelection)
    }

    private var mediaTypeTitleLowercased: String {
        viewModel.mediaTypeTitle.lowercased()
    }

    private var addFileButtonTitle: String {
        if viewModel.mediaTypeTitle == "Books" {
            return "Add \(viewModel.mediaFileTypeTitle) Ebook"
        }
        return "Add \(viewModel.mediaFileTypeTitle)"
    }

    @ViewBuilder
    private var addFileButton: some View {
        Button {
            bookLibraryModalsModel.isImportingBookFile.toggle()
        } label: {
            Text(addFileButtonTitle)
                .foregroundStyle(.primary)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.footnote)
        .fontWeight(.semibold)
    }

    @ViewBuilder
    private var inlineAddFileButton: some View {
        addFileButton
            .tint(.secondary)
    }

    @ViewBuilder
    private var myBooksHeader: some View {
        Group {
            if showsInlineAddButton {
                HStack(alignment: .firstTextBaseline) {
                    Text("My \(viewModel.mediaTypeTitle)")
                    Spacer()
                    if !isMyBooksEmpty {
                        inlineAddFileButton
                    }
                }
            } else {
                Text("My \(viewModel.mediaTypeTitle)")
            }
        }
        .accessibilityIdentifier("BookLibrary.MyBooks.Header")
    }

    private var editorsPicksHeader: some View {
        Text("Editor's Picks")
            .accessibilityIdentifier("BookLibrary.EditorsPicks.Header")
    }

    @ViewBuilder
    private var myBooksSection: some View {
        if isMyBooksEmpty {
            EmptyStateBoxView(
                title: Text("Discover and add \(mediaTypeTitleLowercased)"),
                text: Text("Find \(mediaTypeTitleLowercased) to add in the Editor's Picks section. Add your own \(mediaTypeTitleLowercased) as long as you have the \(viewModel.mediaFileTypeTitle) files."),
                systemImageName: "books.vertical"
            ) {
                addFileButton
            }
            .listRowSeparatorIfAvailable(.hidden)
        } else {
            ReaderContentListItems(
                viewModel: readerContentListViewModel,
                entrySelection: localContentSelection,
                includeSource: false,
                alwaysShowThumbnails: true,
                showSeparators: false,
                useCardBackground: false,
                clearRowBackground: true,
                customMenuOptions: customMenuOptions
            )
            .modifier {
#if os(iOS)
                if #available(iOS 16, *) {
                    $0.listRowSpacing(15)
                } else {
                    $0
                }
#else
                $0
#endif
            }
        }
    }

    @ViewBuilder
    var list: some View {
        List(selection: localContentSelection) {
            if #available(iOS 17, macOS 14.0, *) {
                Section(isExpanded: $isMyBooksExpanded) {
                    myBooksSection
                } header: {
                    myBooksHeader
                }
            } else {
                Section {
                    myBooksSection
                } header: {
                    myBooksHeader
                }
            }

            if viewModel.fileTypes.contains(.epub) || viewModel.fileTypes.contains(.epubZip) {
                Button {
                    catalogNavigationAction = viewModel.onNavigateToReader
                    catalogModalsModel.showingEbookCatalogs = true
                } label: {
                    Label("Ebook Catalogs", systemImage: "books.vertical")
                }
                .accessibilityIdentifier("BookLibrary.EbookCatalogs")
            }

            if #available(iOS 17, macOS 14.0, *) {
                Section(isExpanded: $isEditorsPicksExpanded) {
                    EditorsPicksView(viewModel: viewModel)
                } header: {
                    editorsPicksHeader
                }
            } else {
                Section {
                    EditorsPicksView(viewModel: viewModel)
                } header: {
                    editorsPicksHeader
                }
            }
        }
#if os(iOS)
        .listStyle(.sidebar)
#endif
        .accessibilityIdentifier("BookLibrary.Root")
        .scrollContentBackgroundIfAvailable(.hidden)
        .task { @MainActor in
            await viewModel.fetchAllData()
        }
        .refreshable {
            await viewModel.fetchAllData()
        }
        .task { @MainActor in
            await loadMyBooks(readerFileManager.files(ofTypes: viewModel.fileTypes) ?? [])
        }
        .onChange(of: readerFileManager.files(ofTypes: viewModel.fileTypes)) { ebookFiles in
            Task { @MainActor in
                guard let ebookFiles else { return }
                await loadMyBooks(ebookFiles)
            }
        }
        .onChange(of: readerContentListViewModel.filteredContentIDs) { filteredFileIDs in
            viewModel.hasLocalFiles = !filteredFileIDs.isEmpty
            guard let loadedFiles = viewModel.loadedFiles else { return }
            Task { @RealmBackgroundActor in
                guard !filteredFileIDs.isEmpty, let realmConfiguration = await readerContentListViewModel.realmConfiguration else { return }
                let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
                try await loadedFiles(filteredFileIDs.compactMap { realm.object(ofType: ContentFile.self, forPrimaryKey: $0) })
            }
        }
    }

    public var body: some View {
        list
            .sheet(isPresented: $catalogModalsModel.showingEbookCatalogs, onDismiss: {
                catalogModalsModel.showingAddCatalog = false
                catalogNavigationAction = nil
            }) {
                BookLibraryCatalogsSheet(
                    bookLibraryModalsModel: catalogModalsModel,
                    onNavigateToReader: catalogNavigationAction
                )
            }
    }
    
    @MainActor
    private func loadMyBooks(_ files: [ContentFile]) async {
        let fileFilter = viewModel.fileFilter
        try? await readerContentListViewModel.load(
            contents: files,
            sortOrder: .createdAt,
            contentFilter: { contentFile in
                guard let fileFilter else { return true }
                return try fileFilter(contentFile)
            }
        )
    }
}

@MainActor
public class BookLibraryViewModel: ObservableObject {
    struct OpenSelection: Equatable, Sendable {
        fileprivate let generation: UInt64
    }

    struct OpenNavigationClaim {
        let isCurrent: @MainActor () -> Bool
    }

    struct OpenStageOperations {
        let resolveDownloadable: @MainActor () async throws -> Bool
        let existsLocally: @MainActor () async -> Bool
        let importContent: @MainActor (Bool) async throws -> Bool
        let loadContent: @MainActor () async throws -> Bool
        let navigate: @MainActor (OpenNavigationClaim) async throws -> Void
        let publishNavigation: @MainActor () -> Void
    }
    nonisolated public static let defaultOPDSURL = URL(string: "https://reader.manabi.io/static/reader/books/opds/index.xml")!

    public let mediaTypeTitle: String
    public let mediaFileTypeTitle: String
    let opdsURL: URL
    let fileTypes: [UTType]
    let fileFilter: ((ContentFile) throws -> Bool)?
    let loadedFiles: (@RealmBackgroundActor ([ContentFile]) async throws -> Void)?

    public init(
        mediaTypeTitle: String = "Books",
        mediaFileTypeTitle: String = "EPUB",
        opdsURL: URL = BookLibraryViewModel.defaultOPDSURL,
        fileTypes: [UTType] = [.epub, .epubZip],
        fileFilter: ((ContentFile) throws -> Bool)? = nil,
        loadedFiles: (@RealmBackgroundActor ([ContentFile]) async throws -> Void)? = nil,
        onNavigateToReader: (() -> Void)? = nil
    ) {
        self.mediaTypeTitle = mediaTypeTitle
        self.mediaFileTypeTitle = mediaFileTypeTitle
        self.opdsURL = opdsURL
        self.fileTypes = fileTypes
        self.fileFilter = fileFilter
        self.loadedFiles = loadedFiles
        self.onNavigateToReader = onNavigateToReader
        let requiresEPUB = fileTypes.contains(.epub) || fileTypes.contains(.epubZip)
        publicationFetcher = { url in
            await BookLibraryViewModel.fetchPublications(
                from: url, requiresEPUB: requiresEPUB, alternateFileTypes: fileTypes
            )
        }
    }

    @Published var editorsPicks: [Publication] = []
    @Published var errorMessage: String?
    @Published public var hasLocalFiles = false
    @Published public var onNavigateToReader: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()

    var publicationFetcher: @MainActor (URL) async -> ([Publication], String?)

    private var editorsPicksFetchGeneration: UInt64 = 0
    private var editorsPicksFetchTask: Task<Void, Never>?
    private var openSelectionGeneration: UInt64 = 0
    private var openSelectionTask: Task<Void, Never>?
    private var activeOpenPublicationID: Publication.ID?

    func localCopies(in manager: ReaderFileManager) -> BookLibraryLocalCopies? {
        guard let files = manager.files(ofTypes: fileTypes) else { return nil }
        let filteredFiles = fileFilter.map { filter in
            files.filter { file in (try? filter(file)) == true }
        } ?? files
        return BookLibraryLocalCopies(filteredFiles, publications: editorsPicks)
    }

    @discardableResult
    func startOpenSelection(
        publicationID: Publication.ID? = nil,
        _ operation: @escaping @MainActor (OpenSelection) async -> Void
    ) -> Task<Void, Never>? {
        guard !Task.isCancelled else { return nil }
        if let publicationID, activeOpenPublicationID == publicationID { return openSelectionTask }
        openSelectionTask?.cancel()
        openSelectionGeneration &+= 1
        activeOpenPublicationID = publicationID
        let selection = OpenSelection(generation: openSelectionGeneration)
        let task = Task { @MainActor [weak self] in
            guard let self, self.isCurrentOpenSelection(selection) else {
                return
            }
            await operation(selection)
            if self.isCurrentOpenSelection(selection) {
                self.openSelectionTask = nil
                self.activeOpenPublicationID = nil
            }
        }
        openSelectionTask = task
        return task
    }

    func isCurrentOpenSelection(_ selection: OpenSelection) -> Bool {
        !Task.isCancelled && selection.generation == openSelectionGeneration
    }

    func cancelOpenSelection(for publicationID: Publication.ID? = nil) {
        if let publicationID, activeOpenPublicationID != publicationID { return }
        openSelectionGeneration &+= 1
        openSelectionTask?.cancel()
        openSelectionTask = nil
        activeOpenPublicationID = nil
    }

    func localContentSelectionBinding(_ selection: Binding<String?>) -> Binding<String?> {
        Binding(
            get: { selection.wrappedValue },
            set: { [weak self] value, transaction in
                // A local row can open while the library remains visible.
                // Every nonnil write is a selection, including a repeated key.
                if value != nil {
                    self?.cancelOpenSelection()
                }
                selection.transaction(transaction).wrappedValue = value
            }
        )
    }

    func fetchAllData() async {
        // A cancelled entrant must not revoke a healthy current producer.
        guard !Task.isCancelled else { return }
        let task = startEditorsPicksFetch()
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    func fetchEditorsPicks() -> Task<Void, Never> {
        startEditorsPicksFetch()
    }

    @discardableResult
    private func startEditorsPicksFetch() -> Task<Void, Never> {
        editorsPicksFetchTask?.cancel()
        editorsPicksFetchGeneration &+= 1
        let generation = editorsPicksFetchGeneration
        let fetcher = publicationFetcher
        let url = opdsURL

        let task = Task { @MainActor [weak self] in
            defer {
                if self?.editorsPicksFetchGeneration == generation {
                    self?.editorsPicksFetchTask = nil
                }
            }
            // Retry can be replaced or its owner released before this task starts.
            guard !Task.isCancelled,
                  self?.editorsPicksFetchGeneration == generation else { return }
            let (publications, errorMessage) = await fetcher(url)
            guard let self,
                  !Task.isCancelled,
                  self.editorsPicksFetchGeneration == generation
            else {
                return
            }

            if let activeID = self.activeOpenPublicationID {
                let previous = self.editorsPicks.first(where: { $0.id == activeID })
                let exactMatch = publications.first(where: { $0.id == activeID })
                let contentMatch: Publication? = {
                    guard let previous, exactMatch == nil else { return nil }
                    return publications.first(where: {
                        $0.title == previous.title
                            && $0.author == previous.author
                            && $0.publicationDate == previous.publicationDate
                    && $0.publicationCivilYear == previous.publicationCivilYear
                            && $0.coverURL == previous.coverURL
                            && $0.downloadURL == previous.downloadURL
                            && $0.summary == previous.summary
                            && $0.downloadMediaType == previous.downloadMediaType
                    })
                }()
                if let exactMatch, exactMatch == previous {
                    // Unchanged publication with identical ID.
                } else if let contentMatch {
                    self.activeOpenPublicationID = contentMatch.id
                } else {
                    self.cancelOpenSelection(for: activeID)
                }
            }
            self.editorsPicks = publications
            self.errorMessage = errorMessage.map { _ in
                "\(self.mediaTypeTitle) editor's picks are unavailable. Pull to refresh or try again later."
            }
        }
        editorsPicksFetchTask = task
        return task
    }

    @MainActor
    public static func refreshDownloadedEditorsPicks(readerFileManager: ReaderFileManager = .shared) async {
        let (publications, _) = await Self.fetchPublications(from: Self.defaultOPDSURL)
        await refreshDownloadedEditorsPicks(publications: publications, readerFileManager: readerFileManager)
    }

    @MainActor
    static func refreshDownloadedEditorsPicks(
        publications: [Publication],
        readerFileManager: ReaderFileManager = .shared
    ) async {
        guard !publications.isEmpty else { return }

        var downloads = Set<Downloadable>()
        for publication in publications {
            guard
                let downloadURL = publication.downloadURL,
                let downloadable = try? await readerFileManager.downloadable(
                    url: downloadURL, name: publication.title, mediaType: publication.downloadMediaType
                )
            else {
                continue
            }
            let existsLocally = await downloadable.existsLocally()
            guard existsLocally else { continue }
            downloads.insert(downloadable)
        }
        if !downloads.isEmpty {
            await DownloadController.shared.ensureDownloaded(downloads)
            for download in downloads {
                _ = try? await readerFileManager.ensureImported(downloadable: download)
            }
        }
    }

    /// Convert the parser's publication graph to detached Reader values.
    /// Standalone OPDS entry documents have the same Reader presentation as
    /// feed entries; navigation/empty feeds remain the loader's responsibility.
    static func mappedPublications(
        in document: ParseData,
        relativeTo url: URL,
        requiresEPUB: Bool = true,
        alternateFileTypes: [UTType]? = nil
    ) -> [Publication]? {
        let publications: [LakeOfFireOPDS.Publication]
        // The catalog UI presents one list. Keep books from declared groups
        // after top-level books, preserving each collection's publication order.
        let entries = (document.feed?.publications ?? [])
            + (document.feed?.groups.flatMap(\.publications) ?? [])
        if !entries.isEmpty {
            publications = entries
        } else if let standalone = document.publication {
            publications = [standalone]
        } else {
            return nil
        }
        return publications.map { publication in
            let coverURL = publication.images.first(withRel: .cover)?.url(relativeTo: url)
                ?? publication.images.first(withRel: .opdsImage)?.url(relativeTo: url)
                ?? publication.images.first(withRel: .opdsImageThumbnail)?.url(relativeTo: url)
                // OPDS 2.0 images already identify visual representations;
                // the collection's links do not require legacy image relations.
                ?? publication.images.lazy.compactMap { $0.url(relativeTo: url) }.first
            let acquisition = publication.downloadAcquisition(
                relativeTo: url, requiresEPUB: requiresEPUB
            ) { resourceURL, mediaType in
                guard let alternateFileTypes else { return true }
                return Self.matchesAlternateMedia(resourceURL, mediaType: mediaType, fileTypes: alternateFileTypes)
            }
            return Publication(
                title: publication.metadata.title,
                author: publication.metadata.authors.map(\.name).joined(separator: ", "),
                publicationDate: publication.metadata.published,
                coverURL: coverURL,
                downloadURL: acquisition?.url,
                summary: publication.metadata.description ?? publication.metadata.subtitle,
                downloadMediaType: acquisition?.mediaType,
                publicationCivilYear: publication.metadata.publicationCivilYear,
                catalogIdentifier: publication.metadata.identifier
            )
        }
    }

    private static func matchesAlternateMedia(_ url: URL, mediaType: String?, fileTypes: [UTType]) -> Bool {
        // Outside EPUB, the importer derives the file type from the destination name.
        let filenameExtension = (url.lastPathComponent as NSString).pathExtension.lowercased()
        guard let filenameType = UTType(filenameExtension: filenameExtension),
              fileTypes.contains(where: { filenameType.conforms(to: $0) }) else { return false }
        guard let mediaType, !mediaType.isEmpty, mediaType != "application/octet-stream" else { return true }
        guard let declaredType = UTType(mimeType: mediaType) else { return false }
        return fileTypes.contains(where: { declaredType.conforms(to: $0) })
    }

    static func fetchPublications(
        from url: URL, session: URLSession = .shared, requiresEPUB: Bool = true,
        alternateFileTypes: [UTType]? = nil
    ) async -> ([Publication], String?) {
        let result = await fetchCatalogPage(
            .first(url), session: session, requiresEPUB: requiresEPUB, alternateFileTypes: alternateFileTypes
        )
        switch result {
        case let .page(page): return (page.publications, nil)
        case let .failure(message): return ([], message)
        case .cycle: return ([], BookCatalogPageLoad.cycleMessage)
        case .cancelled: return ([], nil)
        }
    }

    static func fetchCatalogPage(
        _ request: BookCatalogPageRequest,
        session: URLSession = .shared,
        requiresEPUB: Bool = true,
        alternateFileTypes: [UTType]? = nil
    ) async -> BookCatalogPageLoad {
        let isContinuation: Bool
        var visited: Set<URL>
        switch request {
        case .first:
            isContinuation = false
            visited = []
        case let .next(_, previousDocuments):
            isContinuation = true
            visited = previousDocuments
        }

        guard var requestURL = validatedCatalogDocumentURL(request.url) else {
            return .failure("Invalid catalog URL")
        }
        do {
            while true {
                try Task.checkCancellation()
                guard visited.insert(requestURL).inserted else { return .cycle }
                let document = try await OPDSParser.parseURL(url: requestURL, session: session)
                try Task.checkCancellation()
                guard let documentURL = validatedCatalogDocumentURL(document.documentURL) else {
                    return .failure("Invalid catalog URL")
                }
                if documentURL != requestURL, !visited.insert(documentURL).inserted {
                    return .cycle
                }

                let publications = mappedPublications(
                    in: document, relativeTo: documentURL, requiresEPUB: requiresEPUB,
                    alternateFileTypes: alternateFileTypes
                )
                let nextURL = document.feed?.links.lazy
                    .filter { $0.rels.contains(.next) }
                    .compactMap { $0.url(relativeTo: documentURL).flatMap(validatedCatalogDocumentURL) }
                    .first(where: { !visited.contains($0) })
                if let publications {
                    return .page(BookCatalogPage(publications: publications, nextURL: nextURL, visited: visited))
                }
                // A continuation owns exactly one response, including an empty page.
                if isContinuation {
                    return .page(BookCatalogPage(publications: [], nextURL: nextURL, visited: visited))
                }

                let isAllBooksLink: (LakeOfFireOPDS.Link) -> Bool = { $0.title?.hasPrefix("All Books") == true }
                if let feed = document.feed,
                   let allBooksLink = feed.navigation.first(where: isAllBooksLink)
                    ?? feed.groups.lazy.flatMap(\.navigation).first(where: isAllBooksLink) {
                    guard let url = allBooksLink.url(relativeTo: documentURL).flatMap(validatedCatalogDocumentURL) else {
                        return .failure("Invalid 'All Books' URL")
                    }
                    requestURL = url
                } else if let nextURL {
                    return .page(BookCatalogPage(publications: [], nextURL: nextURL, visited: visited))
                } else {
                    return .failure("No publications or navigable links found")
                }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { return .cancelled }
            return .failure("Failed to fetch data: \(error.localizedDescription)")
        }
    }

    static func validatedCatalogDocumentURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        // Fragments address positions in one response. Preserve the query and its spelling.
        components.fragment = nil
        return components.url
    }

    @MainActor
    func open(
        selection: OpenSelection,
        stages: OpenStageOperations
    ) async throws {
        try await Self.runOpenStages(
            stages: stages,
            shouldContinue: { [weak self] in
                self?.isCurrentOpenSelection(selection) == true
            }
        )
    }

    static func shouldLoadNewReaderContent(_ contentURL: URL, currentPageURL: URL) -> Bool {
        !contentURL.matchesReaderURL(currentPageURL)
    }

    @MainActor
    private static func runOpenStages(
        stages: OpenStageOperations,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async throws {
        guard shouldContinue() else { return }
        guard try await stages.resolveDownloadable() else { return }
        guard shouldContinue() else { return }

        let existsLocally = await stages.existsLocally()
        guard shouldContinue() else { return }
        guard try await stages.importContent(existsLocally) else { return }
        guard shouldContinue() else { return }
        guard try await stages.loadContent() else { return }
        guard shouldContinue() else { return }

        try await stages.navigate(
            OpenNavigationClaim(isCurrent: shouldContinue)
        )
        guard shouldContinue() else { return }
        stages.publishNavigation()
    }

    @MainActor
    static func openDownloaded(
        stages: OpenStageOperations,
        shouldOpen: @escaping @MainActor () -> Bool = { true }
    ) async throws {
        try await runOpenStages(
            stages: stages,
            shouldContinue: {
                !Task.isCancelled && shouldOpen()
            }
        )
    }

    @MainActor
    public static func openDownloaded(
        publication: Publication,
        readerFileManager: ReaderFileManager = .shared,
        readerContent: ReaderContent,
        navigator: WebViewNavigator,
        readerModeViewModel: ReaderModeViewModel,
        shouldOpen: @escaping @MainActor () -> Bool = { true },
        onNavigateToReader: (() -> Void)? = nil
    ) async throws {
        guard !Task.isCancelled, shouldOpen() else { return }
        guard let downloadURL = publication.downloadURL else { throw BookSelectionError.downloadUnavailable }
        guard let descriptor = try await readerFileManager.downloadable(
            url: downloadURL, name: publication.title, mediaType: publication.downloadMediaType
        ) else {
            guard !Task.isCancelled, shouldOpen() else { return }
            throw BookSelectionError.storageUnavailable
        }
        try await openDownloaded(
            download: DownloadController.shared.downloadable(for: descriptor.id) ?? descriptor,
            readerFileManager: readerFileManager,
            readerContent: readerContent,
            navigator: navigator,
            readerModeViewModel: readerModeViewModel,
            shouldOpen: shouldOpen,
            onNavigateToReader: onNavigateToReader
        )
    }

    @MainActor
    static func openDownloaded(
        download: Downloadable,
        readerFileManager: ReaderFileManager,
        readerContent: ReaderContent,
        navigator: WebViewNavigator,
        readerModeViewModel: ReaderModeViewModel,
        shouldOpen: @escaping @MainActor () -> Bool,
        onNavigateToReader: (() -> Void)?
    ) async throws {
        var importedURL: URL?
        var content: (any ReaderContentProtocol)?
        let canOpen = { @MainActor in
            !Task.isCancelled && shouldOpen() && !download.isActive && !download.isFailed
        }
        let stages = OpenStageOperations(
            resolveDownloadable: { true },
            existsLocally: { canOpen() },
            importContent: { isIdle in
                // ensureImported validates the receipt and installed bytes.
                guard isIdle else { return false }
                importedURL = try await readerFileManager.ensureImported(downloadable: download)
                guard canOpen() else { return false }
                guard importedURL != nil else { throw BookSelectionError.downloadUnavailable }
                return true
            },
            loadContent: {
                guard let importedURL else { return false }
                content = try await ReaderContentLoader.load(
                    url: importedURL,
                    persist: true,
                    countsAsHistoryVisit: true,
                    source: "BookLibraryView.openDownloaded"
                )
                guard canOpen() else { return false }
                guard content != nil else { throw BookSelectionError.libraryCopyUnavailable }
                return true
            },
            navigate: { claim in
                guard let content, canOpen(), Self.shouldLoadNewReaderContent(
                    content.url,
                    currentPageURL: readerContent.pageURL
                ) else { return }
                try await navigator.load(
                    content: content,
                    readerFileManager: readerFileManager,
                    readerModeViewModel: readerModeViewModel,
                    shouldLoad: claim.isCurrent
                )
            },
            publishNavigation: { onNavigateToReader?() }
        )
        try await openDownloaded(stages: stages, shouldOpen: canOpen)
    }
}

public struct Publication: Identifiable, Hashable {
    public let id = UUID()
    public var title: String
    public var author: String?
    public var publicationDate: Date?
    public var coverURL: URL?
    public var downloadURL: URL?
    public var summary: String?
    public var hasContentAudio = false
    public var downloadMediaType: String?
    public var publicationCivilYear: Int? = nil
    var catalogIdentifier: String? = nil

    var publicationYearText: String? {
        guard let publicationDate else { return nil }
        if let publicationCivilYear { return String(publicationCivilYear) }
        return Calendar.current.dateComponents([.year], from: publicationDate).year.map { String($0) }
    }
}
