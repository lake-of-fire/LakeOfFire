import LakeOfFireWeb
import LakeOfFireFiles
import SwiftUI
import DebouncedOnChange
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import RealmSwift
import RealmSwiftGaps
import SwiftUtilities
import Pow
import LakeKit

fileprivate enum ReaderContentHorizontalListLayout {
    static let groupBoxContentInsets = EdgeInsets(top: 11, leading: 11, bottom: 11, trailing: 11)
}

fileprivate struct ReaderContentCellButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.06 : 0)
            .conditionalEffect(.pushDown, condition: configuration.isPressed)
    }
}

/// Captures tap-only navigation/reader dependencies once per horizontal list
/// inside a zero-layout leaf view so `ReaderContent` / `ReaderModeViewModel`
/// updates never invalidate mounted horizontal cards.
@MainActor
fileprivate final class ReaderContentHorizontalListOpenContext {
    weak var readerContent: ReaderContent?
    weak var readerModeViewModel: ReaderModeViewModel?
    weak var navigator: WebViewNavigator?
    var contentSelectionNavigationHint: ((URL, String) -> Void)?
    var errorMessageBinding: Binding<String>?
}

@MainActor
fileprivate struct ReaderContentHorizontalListOpenContextCapture: View {
    let context: ReaderContentHorizontalListOpenContext

    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @Environment(\.contentSelectionNavigationHint) private var contentSelectionNavigationHint
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerModeViewModel: ReaderModeViewModel
    @AppStorage("errorMessage") private var errorMessage = ""

    private func syncContext() {
        context.readerContent = readerContent
        context.readerModeViewModel = readerModeViewModel
        context.navigator = navigator
        context.contentSelectionNavigationHint = contentSelectionNavigationHint
        context.errorMessageBinding = $errorMessage
    }

    var body: some View {
        syncContext()
        return Color.clear
            .onAppear {
                syncContext()
            }
    }
}

/// Only allocated for `ContentFile` cards so `HistoryRecord`/`FeedEntry`/`Bookmark`
/// carousels pay zero `CloudDriveSyncStatusModel`, `.task`, or `NotificationCenter` cost.
fileprivate struct ReaderContentHorizontalFileSyncStatusModifier: ViewModifier {
    let contentFile: ContentFile
    @StateObject private var cloudDriveSyncStatusModel = CloudDriveSyncStatusModel()

    func body(content: Content) -> some View {
        content
            .environmentObject(cloudDriveSyncStatusModel)
            .modifier(ReaderFileStatusRefreshModifier(
                item: contentFile,
                statusModel: cloudDriveSyncStatusModel
            ))
    }
}

fileprivate struct ReaderContentHorizontalOptionalFileSyncStatusModifier: ViewModifier {
    let contentFile: ContentFile?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let contentFile {
            content.modifier(ReaderContentHorizontalFileSyncStatusModifier(contentFile: contentFile))
        } else {
            content
        }
    }
}

fileprivate struct ReaderContentInnerHorizontalListItem<C: ReaderContentProtocol>: View {
    var content: C
    let includeSource: Bool
    let maxCellHeight: CGFloat
    let customMenuOptions: ((C) -> AnyView)?
    let contentSelection: Binding<String?>
    let onContentSelected: ((C) -> Void)?
    let openContext: ReaderContentHorizontalListOpenContext

    @Environment(\.stackListStyle) private var stackListStyle
    @Environment(\.controlSize) private var controlSize

    @State private var measuredPhysicalCoverWidth: CGFloat?

    private var usesCompactControlSize: Bool {
        controlSize == .small || controlSize == .mini
    }

    private var effectiveMaxCellHeight: CGFloat {
        usesCompactControlSize ? max(1, maxCellHeight * 0.4) : maxCellHeight
    }

    private var baseCardWidth: CGFloat {
        usesCompactControlSize ? cardHeight * 2.75 : maxCellHeight * 2.5
    }
    private var reservedThumbnailSlotWidth: CGFloat { effectiveMaxCellHeight }
    private var measuredThumbnailWidth: CGFloat? {
        guard let measuredPhysicalCoverWidth, measuredPhysicalCoverWidth > 0 else { return nil }
        return min(measuredPhysicalCoverWidth, reservedThumbnailSlotWidth)
    }
    private var thumbnailSlackWidth: CGFloat {
        guard let measuredThumbnailWidth else { return 0 }
        return max(0, reservedThumbnailSlotWidth - measuredThumbnailWidth)
    }

    private var cardWidth: CGFloat {
        guard content.isPhysicalMedia, measuredThumbnailWidth != nil else {
            return baseCardWidth
        }
        let collapsedWidth = baseCardWidth - thumbnailSlackWidth
        return min(baseCardWidth, collapsedWidth)
    }

    private var cardHeight: CGFloat {
        effectiveMaxCellHeight
            + ReaderContentHorizontalListLayout.groupBoxContentInsets.top
            + ReaderContentHorizontalListLayout.groupBoxContentInsets.bottom
    }

    var body: some View {
        if !content.isInvalidated { liveCard }
    }

    private var liveCard: some View {
        Button {
            guard !content.isInvalidated else { return }
            let selection = content.compoundKey
            contentSelection.wrappedValue = selection
            if let onContentSelected {
                onContentSelected(content)
                Task { @MainActor in
                    if contentSelection.wrappedValue == selection {
                        contentSelection.wrappedValue = nil
                    }
                }
                return
            }
            let currentPageURL = openContext.readerContent?.pageURL ?? URL(string: "about:blank")!
            openContext.contentSelectionNavigationHint?(content.url, selection)
            guard let navigator = openContext.navigator,
                  let readerModeViewModel = openContext.readerModeViewModel else {
                if contentSelection.wrappedValue == selection {
                    contentSelection.wrappedValue = nil
                }
                return
            }
            let errorMessageBinding = openContext.errorMessageBinding
            Task { @MainActor in
                guard !content.isInvalidated, contentSelection.wrappedValue == selection else { return }
                do {
                    try await navigator.openReaderContentSelection(
                        content,
                        currentPageURL: currentPageURL,
                        readerModeViewModel: readerModeViewModel,
                        source: "ReaderContentHorizontalList.selection"
                    )
                } catch {
                    let message = ReaderFileOperationMessageMapper.openMessage(for: error) ?? error.localizedDescription
                    if let errorMessageBinding {
                        errorMessageBinding.wrappedValue = message
                    } else {
                        UserDefaults.standard.set(message, forKey: "errorMessage")
                    }
                    debugPrint("Failed to open reader content from horizontal list", error)
                }
                if contentSelection.wrappedValue == selection {
                    contentSelection.wrappedValue = nil
                }
            }
        } label: {
            GroupBox {
                VStack(spacing: 0) {
                    if let customMenuOptions {
                        content.readerContentCellView(
                            appearance: ReaderContentCellAppearance(
                                maxCellHeight: maxCellHeight,
                                alwaysShowThumbnails: true,
                                isEbookStyle: content.isPhysicalMedia,
                                includeSource: includeSource,
                                thumbnailDimension: maxCellHeight
                            ),
                            customMenuOptions: customMenuOptions
                        )
                        .readerContentCellStyle(.card)
                    } else {
                        content.readerContentCellView(
                            appearance: ReaderContentCellAppearance(
                                maxCellHeight: maxCellHeight,
                                alwaysShowThumbnails: true,
                                isEbookStyle: content.isPhysicalMedia,
                                includeSource: includeSource,
                                thumbnailDimension: maxCellHeight
                            )
                        )
                        .readerContentCellStyle(.card)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .applyStackListGroupBoxStyle(.automatic, defaultIsGrouped: stackListStyle == .grouped)
            .stackListGroupBoxContentInsets(ReaderContentHorizontalListLayout.groupBoxContentInsets)
            .frame(width: cardWidth, height: cardHeight, alignment: .topLeading)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("ReaderContentRow.\(content.compoundKey)")
        .accessibilityLabel(content.titleForDisplay)
        .tint(.secondary)
        .modifier(ReaderContentHorizontalOptionalFileSyncStatusModifier(contentFile: content as? ContentFile))
        .onPreferenceChange(ReaderContentBookCoverRenderedWidthPreferenceKey.self) { width in
            guard !content.isInvalidated, content.isPhysicalMedia, width > 0 else { return }
            guard let measuredPhysicalCoverWidth else {
                self.measuredPhysicalCoverWidth = width
                return
            }
            if abs(measuredPhysicalCoverWidth - width) >= 0.5 {
                self.measuredPhysicalCoverWidth = width
            }
        }
        .onChange(of: content.compoundKey) { _ in
            measuredPhysicalCoverWidth = nil
        }
    }
}

fileprivate struct ReaderContentInnerHorizontalList<C: ReaderContentProtocol>: View {
    var filteredContents: [C]
    var filteredContentIDs: [String]
    let includeSource: Bool
    let customMenuOptions: ((C) -> AnyView)?
    let contentSelection: Binding<String?>
    let onContentSelected: ((C) -> Void)?
    let resetScrollOnAppear: Bool
    let openContext: ReaderContentHorizontalListOpenContext

    @State private var pendingScrollTask: Task<Void, Never>?
    @State private var scrollPositionID: String?
    @ScaledMetric(relativeTo: .headline) private var maxCellHeight: CGFloat = 130
    @Environment(\.controlSize) private var controlSize

    private var usesCompactControlSize: Bool {
        controlSize == .small || controlSize == .mini
    }

    private var effectiveMaxCellHeight: CGFloat {
        usesCompactControlSize ? max(1, maxCellHeight * 0.4) : maxCellHeight
    }

    var body: some View {
        Group {
            if #available(iOS 17, macOS 14, *) {
                ScrollView(.horizontal) {
                    contentStack
                }
                .scrollIndicators(.hidden, axes: .horizontal)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $scrollPositionID, anchor: .leading)
                .onAppear { applyScrollPosition() }
                .onChange(of: filteredContentIDs) { _ in
                    applyScrollPosition()
                }
                .scrollClipDisabled()
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        contentStack
                    }
                    .modifier {
                        if #available(iOS 16, macOS 13, *) {
                            $0.scrollIndicators(.hidden, axes: .horizontal)
                        } else {
                            $0
                        }
                    }
                    .onAppear {
                        scheduleScrollToStart(proxy: proxy)
                    }
                    .onChange(of: filteredContentIDs) { _ in
                        scheduleScrollToStart(proxy: proxy)
                    }
                    .onDisappear {
                        pendingScrollTask?.cancel()
                        pendingScrollTask = nil
                    }
                }
            }
        }
    }

    init(
        filteredContents: [C],
        filteredContentIDs: [String],
        includeSource: Bool,
        customMenuOptions: ((C) -> AnyView)? = nil,
        contentSelection: Binding<String?>,
        onContentSelected: ((C) -> Void)? = nil,
        resetScrollOnAppear: Bool = false,
        openContext: ReaderContentHorizontalListOpenContext
    ) {
        self.filteredContents = filteredContents
        self.filteredContentIDs = filteredContentIDs
        self.includeSource = includeSource
        self.customMenuOptions = customMenuOptions
        self.contentSelection = contentSelection
        self.onContentSelected = onContentSelected
        self.resetScrollOnAppear = resetScrollOnAppear
        self.openContext = openContext
    }

    @MainActor
    private func applyScrollPosition() {
        guard resetScrollOnAppear, let firstID = filteredContentIDs.first else { return }
        Task { @MainActor in
            scrollPositionID = firstID
        }
    }

    private func scheduleScrollToStart(proxy: ScrollViewProxy) {
        guard resetScrollOnAppear, let firstID = filteredContentIDs.first else { return }
        pendingScrollTask?.cancel()
        pendingScrollTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            proxy.scrollTo(firstID, anchor: .leading)
        }
    }

    @ViewBuilder
    private var contentStack: some View {
        let items = readerContentIdentifiedItems(contents: filteredContents, ids: filteredContentIDs)
        LazyHStack(spacing: 15) {
            ForEach(items) { item in
                let content = item.content
                ReaderContentInnerHorizontalListItem(
                    content: content,
                    includeSource: includeSource,
                    maxCellHeight: maxCellHeight,
                    customMenuOptions: customMenuOptions,
                    contentSelection: contentSelection,
                    onContentSelected: onContentSelected,
                    openContext: openContext
                )
                .id(item.id)
            }
        }
        .modifier {
            if #available(iOS 17, macOS 14, *) {
                $0.scrollTargetLayout()
            } else {
                $0
            }
        }
        .frame(minHeight: effectiveMaxCellHeight)
    }
}

public struct ReaderContentHorizontalList<C: ReaderContentProtocol, EmptyState: View>: View {
    let contents: [C]
    let includeSource: Bool
    var contentSelection: Binding<String?>
    let emptyStateView: () -> EmptyState
    let customMenuOptions: ((C) -> AnyView)?
    let onContentSelected: ((C) -> Void)?
    let resetScrollOnAppear: Bool
    let isSourceLoading: Bool
    let postSortTransform: (@ReaderContentListActor ([C]) -> [C])?

    @StateObject private var viewModel = ReaderContentListViewModel<C>()
    @State private var openContext = ReaderContentHorizontalListOpenContext()
    @State private var lastImmediateAsyncLoadIDs: [String]?
    @ScaledMetric(relativeTo: .headline) private var maxCellHeight: CGFloat = 130
    @Environment(\.controlSize) private var controlSize
    var contentFilter: (@ReaderContentListActor (Int, C) async throws -> Bool)? = nil
    var sortOrder = ReaderContentSortOrder.publicationDate

    private var usesCompactControlSize: Bool {
        controlSize == .small || controlSize == .mini
    }

    private var effectiveMaxCellHeight: CGFloat {
        usesCompactControlSize ? max(1, maxCellHeight * 0.4) : maxCellHeight
    }

    private var estimatedRowHeight: CGFloat {
        effectiveMaxCellHeight
            + ReaderContentHorizontalListLayout.groupBoxContentInsets.top
            + ReaderContentHorizontalListLayout.groupBoxContentInsets.bottom
    }

    private var contentIDs: [String] {
        contents.compactMap { $0.isInvalidated ? nil : $0.compoundKey }
    }

    private var effectiveSortOrder: ReaderContentSortOrder? {
        if sortOrder == .providedOrder || contents.isEmpty {
            return nil
        }
        return sortOrder
    }

    private var usesSynchronousFastPath: Bool {
        contentFilter == nil && postSortTransform == nil && effectiveSortOrder == nil
    }

    private var showsLoadingIndicator: Bool {
        if isSourceLoading && contents.isEmpty && viewModel.filteredContents.isEmpty {
            return true
        }
        if usesSynchronousFastPath && !viewModel.filteredContents.isEmpty && !viewModel.isLoading {
            return false
        }
        return viewModel.showLoadingIndicator
    }

    @MainActor
    private func isAlreadyUpToDate(validContents: [C], validIDs: [String]) -> Bool {
        usesSynchronousFastPath
            && viewModel.hasLoadedBefore
            && viewModel.filteredContentIDs == validIDs
            && ReaderContentListViewModel.hasIdenticalLiveBacking(viewModel.filteredContents, validContents)
    }

    @MainActor
    private func loadIfNeeded(contents: [C], ids: [String]) async {
        let validContents = contents.filter { !$0.isInvalidated }
        let validIDs = validContents.count == contents.count ? ids : validContents.map(\.compoundKey)
        if isSourceLoading && validContents.isEmpty {
            return
        }
        if isAlreadyUpToDate(validContents: validContents, validIDs: validIDs) {
            return
        }
        try? await viewModel.load(
            contents: validContents,
            contentFilter: contentFilter,
            sortOrder: effectiveSortOrder,
            postSortTransform: postSortTransform
        )
    }

    public var body: some View {
        let currentIDs = contentIDs
        let isShowingLoading = showsLoadingIndicator
        ZStack {
            if isShowingLoading || !viewModel.filteredContents.isEmpty {
                ReaderContentInnerHorizontalList(
                    filteredContents: viewModel.filteredContents,
                    filteredContentIDs: viewModel.filteredContentIDs,
                    includeSource: includeSource,
                    customMenuOptions: customMenuOptions,
                    contentSelection: contentSelection,
                    onContentSelected: onContentSelected,
                    resetScrollOnAppear: resetScrollOnAppear,
                    openContext: openContext
                )
            }

            if !isShowingLoading, viewModel.filteredContents.isEmpty {
                emptyStateView()
                    .environment(\.emptyStateBoxFillsAvailableHeight, true)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: estimatedRowHeight,
                        idealHeight: estimatedRowHeight,
                        maxHeight: estimatedRowHeight,
                        alignment: .topLeading
                    )
            }

            if isShowingLoading {
                ProgressView()
                    .controlSize(.small)
                    .delayedAppearance()
            }
        }
        .frame(height: estimatedRowHeight, alignment: .top)
        .background {
            if !viewModel.filteredContents.isEmpty, onContentSelected == nil {
                ReaderContentHorizontalListOpenContextCapture(context: openContext)
            }
        }
        .task { @MainActor in
            await loadIfNeeded(contents: contents, ids: currentIDs)
        }
        .onChange(of: isSourceLoading) { stillLoading in
            guard !stillLoading else { return }
            Task { @MainActor in
                await loadIfNeeded(contents: contents, ids: contentIDs)
            }
        }
        .onChange(of: currentIDs) { updatedIDs in
            guard usesSynchronousFastPath || !viewModel.hasLoadedBefore || viewModel.filteredContents.isEmpty else {
                return
            }
            if !usesSynchronousFastPath {
                lastImmediateAsyncLoadIDs = updatedIDs
            }
            Task { @MainActor in
                await loadIfNeeded(contents: contents, ids: updatedIDs)
            }
        }
        .onChange(of: contents, debounceTime: 0.1) { contents in
            let validContents = contents.filter { !$0.isInvalidated }
            let updatedIDs = validContents.map(\.compoundKey)
            if usesSynchronousFastPath {
                if isAlreadyUpToDate(validContents: validContents, validIDs: updatedIDs) {
                    return
                }
                Task { @MainActor in
                    await loadIfNeeded(contents: validContents, ids: updatedIDs)
                }
                return
            }
            if lastImmediateAsyncLoadIDs == updatedIDs {
                lastImmediateAsyncLoadIDs = nil
                return
            }
            Task { @MainActor in
                await loadIfNeeded(contents: validContents, ids: updatedIDs)
            }
        }
    }

    public init(
        contents: [C],
        contentFilter: ((Int, C) async throws -> Bool)? = nil,
        sortOrder: ReaderContentSortOrder? = nil,
        includeSource: Bool,
        contentSelection: Binding<String?>,
        customMenuOptions: ((C) -> AnyView)? = nil,
        onContentSelected: ((C) -> Void)? = nil,
        postSortTransform: (@ReaderContentListActor ([C]) -> [C])? = nil,
        resetScrollOnAppear: Bool = false,
        isSourceLoading: Bool = false,
        @ViewBuilder emptyStateView: @escaping () -> EmptyState
    ) {
        let resolvedSortOrder = sortOrder ?? .publicationDate
        self.contents = contents
        if let contentFilter {
            self.contentFilter = contentFilter
        }
        if let sortOrder {
            self.sortOrder = sortOrder
        }
        self.includeSource = includeSource
        self.contentSelection = contentSelection
        self.customMenuOptions = customMenuOptions
        self.onContentSelected = onContentSelected
        self.postSortTransform = postSortTransform
        self.resetScrollOnAppear = resetScrollOnAppear
        self.isSourceLoading = isSourceLoading
        self.emptyStateView = emptyStateView
        let startsLoaded = !isSourceLoading
            && contentFilter == nil
            && postSortTransform == nil
            && (resolvedSortOrder == .providedOrder || contents.isEmpty)
        _viewModel = StateObject(
            wrappedValue: ReaderContentListViewModel(
                initialContents: contents,
                sortOrder: resolvedSortOrder,
                hasLoadedBefore: startsLoaded
            )
        )
    }
}

public extension ReaderContentHorizontalList where EmptyState == EmptyView {
    init(
        contents: [C],
        includeSource: Bool = false,
        contentFilter: ((C) async throws -> Bool)? = nil,
        sortOrder: ReaderContentSortOrder? = nil
    ) {
        self.init(
            contents: contents,
            contentFilter: contentFilter.map { contentFilter in
                { _, content in
                    try await contentFilter(content)
                }
            },
            sortOrder: sortOrder,
            includeSource: includeSource,
            contentSelection: .constant(nil),
            customMenuOptions: nil,
            onContentSelected: nil,
            postSortTransform: nil,
            resetScrollOnAppear: false
        ) {
            EmptyView()
        }
    }
}
