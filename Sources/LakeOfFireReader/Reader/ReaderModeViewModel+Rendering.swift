import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import SwiftSoup
import SwiftReadability
import CryptoKit
import RealmSwift
import Combine
import RealmSwiftGaps
import LakeKit
import WebKit
import SwiftUtilities
import Perception
import BigSyncKit
import os.signpost


extension ReaderModeViewModel {

    func isIssuedPreparedReaderDocument(for url: URL, navigator: WebViewNavigator) -> Bool {
        guard let dispatched = expectedSyntheticReaderNavigation else { return false }
        return dispatched.navigator === navigator
            && navigator.isCurrent(dispatched.intent)
            && urlsMatchWithoutHashForHotfix(dispatched.url, url)
    }

    func preparedReaderNavigationIsCurrent() -> Bool {
        guard let dispatched = expectedSyntheticReaderNavigation else { return false }
        guard dispatched.navigator?.isCurrent(dispatched.intent) == true else {
            expectedSyntheticReaderNavigation = nil
            publishSyntheticReaderLoaderExpectation(for: nil)
            return false
        }
        return true
    }

    func expectSyntheticReaderLoaderCommit(for baseURL: URL?) {
        expectedSyntheticReaderNavigation = nil
        _ = publishSyntheticReaderLoaderExpectation(for: baseURL)
    }

    @discardableResult
    func publishSyntheticReaderLoaderExpectation(for baseURL: URL?) -> UUID {
        let receipt = UUID()
        syntheticReaderLoaderExpectation = SyntheticReaderLoaderExpectation(receipt: receipt, url: baseURL)
        // @Published sends from willSet. Reentrant updates replace authority
        // immediately; only the outer publisher drains the latest projection.
        guard !isPublishingSyntheticReaderLoaderExpectation else { return receipt }
        isPublishingSyntheticReaderLoaderExpectation = true
        defer { isPublishingSyntheticReaderLoaderExpectation = false }
        while true {
            let latest = syntheticReaderLoaderExpectation
            if expectedSyntheticReaderLoaderURL != latest.url {
                expectedSyntheticReaderLoaderURL = latest.url
            }
            if syntheticReaderLoaderExpectation.receipt == latest.receipt { break }
        }
        return receipt
    }

    func clearSyntheticReaderLoaderExpectation(ifOwnedBy receipt: UUID) {
        guard syntheticReaderLoaderExpectation.receipt == receipt else { return }
        publishSyntheticReaderLoaderExpectation(for: nil)
    }

    func expectsSyntheticReaderLoaderCommit(for url: URL) -> Bool {
        guard let expectedSyntheticReaderLoaderURL = authoritativeSyntheticReaderLoaderURL else { return false }
        if expectedSyntheticReaderNavigation != nil, !preparedReaderNavigationIsCurrent() { return false }
        return urlsMatchWithoutHashForHotfix(
            expectedSyntheticReaderLoaderURL,
            url
        )
    }

    /// Classify before NavigationTaskManager can reserve or defer a selection.
    /// The exact native URL intent can be delivered again after semantic commit
    /// consumes the expectation; a distinct same-document intent cannot inherit it.
    func isPreparedReaderDocumentURLAnnouncement(
        for url: URL, intent: WebViewURLTransitionIntent?
    ) -> Bool {
        guard isReaderModeLoadPending(for: url),
              preparedReaderNavigationIsCurrent(),
              let dispatched = expectedSyntheticReaderNavigation,
              urlsMatchWithoutHashForHotfix(dispatched.url, url) else { return false }
        if let capturedID = dispatched.urlTransitionIntentID {
            guard intent?.isCurrent == true else { return false }
            guard intent?.id == capturedID else {
                expectedSyntheticReaderNavigation = nil
                publishSyntheticReaderLoaderExpectation(for: nil)
                return false
            }
            return true
        }
        guard expectsSyntheticReaderLoaderCommit(for: url) else { return false }
        if let intent {
            guard intent.isCurrent, intent.destinationURL.matchesReaderURL(url) else { return false }
            expectedSyntheticReaderNavigation?.urlTransitionIntentID = intent.id
        }
        return true
    }

    @discardableResult
    func consumeSyntheticReaderLoaderExpectationIfNeeded(for url: URL) -> Bool {
        if expectsSyntheticReaderLoaderCommit(for: url) {
            publishSyntheticReaderLoaderExpectation(for: nil)
            return true
        }
        return false
    }

    func updatePendingReaderModeURL(_ newValue: URL?) {
        if let newValue, newValue.absoluteString == "about:blank" {
            return
        }
        let canonicalNewValue = newValue?.canonicalReaderContentURLForHotfix()
        pendingReaderModeURL = canonicalNewValue
    }

    func normalizedPendingMatchKey(for url: URL?) -> String? {
        guard let url else { return nil }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        if let snippetKey = canonicalURL.snippetKey {
            return "snippet:\(snippetKey)"
        }
        return canonicalURL.removingFragmentIfNeeded().absoluteString
    }

    func pendingKeysMatch(_ lhs: URL?, _ rhs: URL?) -> Bool {
        normalizedPendingMatchKey(for: lhs) == normalizedPendingMatchKey(for: rhs)
    }

    func canonicalRenderKey(_ url: URL) -> String {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        return normalizedPendingMatchKey(for: canonicalURL) ?? canonicalURL.absoluteString
    }

    @MainActor
    public func currentRenderGenerationDescription(for url: URL) -> String {
        renderGenerationDescription(for: canonicalRenderKey(url))
    }

    func renderGenerationDescription(for key: String) -> String {
        if let activeGeneration = activeRendersByURL[key]?.generation {
            return activeGeneration.uuidString
        }
        if completedRenderOwner?.key == key {
            return completedRenderOwner?.generation.uuidString ?? "nil"
        }
        return "nil"
    }

    func isCurrentOrCompletedRenderReady(
        for url: URL,
        reportedGeneration: UUID?
    ) -> Bool {
        let key = canonicalRenderKey(url)
        guard renderAccountIsCurrent(for: url) else { return false }
        let active = activeRendersByURL[key]
        let activeGeneration = active.flatMap {
            !$0.task.isCancelled && $0.originatingContentIsCurrent()
                && ($0.hasDispatchedHTML || $0.documentBindingIsCurrent()) ? $0.generation : nil
        }
        let hasCompletedOwner = completedRenderOwner?.key == key
        let completedGeneration = hasCompletedOwner && completedRenderOwner?.contentIsCurrent?() != false
            ? completedRenderOwner?.generation : nil
        // Rejected render authority cannot adopt legacy nil-generation readiness.
        if (active != nil || hasCompletedOwner), activeGeneration == nil, completedGeneration == nil {
            return false
        }
        return readerModeReadyGenerationIsCurrent(
            activeGeneration: activeGeneration,
            completedGeneration: completedGeneration,
            reportedGeneration: reportedGeneration
        )
    }

    func renderAccountIsCurrent(for url: URL) -> Bool {
        let key = canonicalRenderKey(url)
        let accountSession: AccountSessionSnapshot?
        let accountBoundaryID: AccountSessionBoundaryID?
        if let render = activeRendersByURL[key] {
            accountSession = render.accountSession
            accountBoundaryID = render.accountBoundaryID
        } else if let completed = completedRenderOwner, completed.key == key {
            accountSession = completed.accountSession
            accountBoundaryID = completed.accountBoundaryID
        } else {
            return true
        }
        return readerAccountSessionAccess?.snapshot == accountSession
            && readerAccountSessionAccess?.boundaryID == accountBoundaryID
    }

    func urlMatchesLastRendered(_ url: URL) -> Bool {
        guard let lastRenderedURL else { return false }
        return pendingKeysMatch(lastRenderedURL, url)
    }

    func hasActiveRender(for url: URL) -> Bool {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key] else {
            return false
        }
        guard !render.task.isCancelled, render.originatingContentIsCurrent(),
              canReuseRender(render) else {
            retireRender(forKey: key, ifOwnedBy: render.generation)
            return false
        }
        return true
    }

    func canReuseRender(_ render: ActiveRender) -> Bool {
        if render.hasDispatchedHTML { return true }
        guard render.documentBindingIsCurrent() else { return false }
        guard let sourceID = render.sourceNavigationProgressID else { return true }
        return navigator?.canContinueReaderModeNavigation(from: sourceID) != false
    }

    func ownsRender(for url: URL, generation: UUID) -> Bool {
        activeRendersByURL[canonicalRenderKey(url)]?.generation == generation
    }

    func retireRender(forKey key: String, ifOwnedBy generation: UUID? = nil) {
        if let generation, activeRendersByURL[key]?.generation != generation { return }
        let retired = activeRendersByURL.removeValue(forKey: key)
        if let sourceID = retired?.sourceNavigationProgressID {
            navigator?.retireReaderModeProgressSource(sourceID)
        }
        if let retired, completedRenderOwner?.generation == retired.generation {
            completedRenderOwner = nil
        }
        retired?.task.cancel()
    }

    func recordOwnedHTMLDispatch(
        for url: URL, generation: UUID,
        contentIsCurrent: @escaping @MainActor () -> Bool
    ) {
        guard isCurrentRender(for: url, generation: generation) else { return }
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key] else { return }
        activeRendersByURL[key]?.hasDispatchedHTML = true
        completedRenderOwner = CompletedRenderOwner(
            key: key, generation: generation,
            accountSession: render.accountSession, accountBoundaryID: render.accountBoundaryID,
            sourceNavigationProgressID: render.sourceNavigationProgressID,
            contentIsCurrent: contentIsCurrent
        )
    }

    func isCurrentRender(for url: URL, generation: UUID) -> Bool {
        guard let render = activeRendersByURL[canonicalRenderKey(url)],
              render.originatingContentIsCurrent(),
              render.hasDispatchedHTML || render.documentBindingIsCurrent() else { return false }
        return readerModeRenderGenerationIsCurrent(
            activeGeneration: render.generation,
            expectedGeneration: generation,
            taskIsCancelled: Task.isCancelled
        )
    }

    func cancelReaderModeLoad(
        for url: URL,
        ifOwnedBy generation: UUID,
        readerContent: ReaderContent,
        originatingContentIsCurrent: @MainActor () -> Bool
    ) {
        guard ownsRender(for: url, generation: generation) else { return }
        guard originatingContentIsCurrent(),
              let render = activeRendersByURL[canonicalRenderKey(url)],
              canReuseRender(render) else {
            let key = canonicalRenderKey(url)
            if activeRendersByURL[key]?.hasDispatchedHTML != true {
                retireRender(forKey: key, ifOwnedBy: generation)
            }
            return
        }
        ReaderSnippetFinalDocumentDiagnostics.record("render-cancel", contentURL: url, generation: generation)
        cancelReaderModeLoad(for: url, readerContent: readerContent)
    }

    func markReaderModeLoadComplete(for url: URL, ifOwnedBy generation: UUID) {
        guard isCurrentRender(for: url, generation: generation) else { return }
        markReaderModeLoadComplete(for: url)
    }

    @MainActor
    func shouldSkipDuplicateLoaderRender(for url: URL) -> (skip: Bool, reason: String) {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        guard renderAccountIsCurrent(for: canonicalURL) else {
            return (false, "retiredAccount")
        }
        if hasActiveRender(for: canonicalURL) {
            return (true, "activeRender")
        }
        if pendingKeysMatch(pendingReaderModeURL, canonicalURL), readabilityContent != nil {
            return (true, "pendingWithReadability")
        }
        if pendingKeysMatch(lastRenderedURL, canonicalURL), readabilityContent != nil {
            return (true, "alreadyRenderedWithReadability")
        }
        return (false, "none")
    }

    func finishRenderTask(for url: URL, generation: UUID) {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key], render.generation == generation else { return }
        if !render.hasDispatchedHTML, render.sourceNavigationProgressID != nil {
            ReaderArticleRenderTrace.record("Reader Loader Render Ended Without Dispatch", url: url, generation: generation)
        }
        // A dispatched document keeps the progress source until it is ready.
        activeRendersByURL.removeValue(forKey: key)
        if !render.hasDispatchedHTML, let sourceID = render.sourceNavigationProgressID {
            navigator?.retireReaderModeProgressSource(sourceID)
        }
    }

    func cancelActiveRender(for url: URL) {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let key = canonicalRenderKey(canonicalURL)
        retireRender(forKey: key)
    }

    func cancelOtherActiveRenders(except keyToKeep: String?) {
        let staleKeys = activeRendersByURL.keys.filter { $0 != keyToKeep }
        for staleKey in staleKeys {
            retireRender(forKey: staleKey)
        }
    }

    @discardableResult
    @MainActor
    func startRenderTaskIfNeeded(
        for url: URL,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool,
        documentBindingIsCurrent: @escaping @MainActor () -> Bool,
        scriptCaller: WebViewScriptCaller,
        processingAccount: ReaderModeProcessingAccount?,
        sourceNavigationProgressID: UUID? = nil,
        operation: @escaping @ReaderViewModelActor (_ generation: UUID) async -> Void
    ) -> Bool {
        guard originatingContentIsCurrent(), documentBindingIsCurrent() else { return false }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let key = canonicalRenderKey(canonicalURL)
        cancelOtherActiveRenders(except: key)

        // Reuse work only for its still-current owner. A replacement selection
        // at the same URL needs its own render instead of inheriting or waiting
        // for an obsolete task that will correctly discard its output.
        if hasActiveRender(for: canonicalURL), let active = activeRendersByURL[key] {
            if active.scriptCaller === scriptCaller,
               active.documentBindingToken == scriptCaller.currentJavaScriptBindingToken {
                // An admitted duplicate keeps the shared preparation's failure owner.
                activeRendersByURL[key]?.preparationFailureRevision = preparationFailureRevision
                return false
            }
            // Current work belongs to its caller and binding. Another live caller
            // must not inherit preparation destined for the previous document.
            retireRender(forKey: key, ifOwnedBy: active.generation)
        }

        let generation = UUID()
        expectedSyntheticReaderNavigation = nil
        ReaderArticleRenderTrace.record("Reader Render Start", url: canonicalURL, generation: generation)
        ReaderSnippetFinalDocumentDiagnostics.record("render-start", contentURL: canonicalURL, generation: generation)
        completedRenderOwner = nil
        let task = Task { @ReaderViewModelActor [weak self] in
            guard let self else { return }
            await ReaderModeProcessingAccountContext.$account.withValue(processingAccount) {
                await operation(generation)
            }
            await self.finishRenderTask(for: canonicalURL, generation: generation)
        }
        activeRendersByURL[key] = ActiveRender(
            task: task,
            generation: generation,
            originatingContentIsCurrent: originatingContentIsCurrent,
            documentBindingIsCurrent: documentBindingIsCurrent,
            scriptCaller: scriptCaller,
            documentBindingToken: scriptCaller.currentJavaScriptBindingToken,
            preparationFailureRevision: preparationFailureRevision,
            accountSession: processingAccount?.snapshot,
            accountBoundaryID: processingAccount?.access.boundaryID,
            sourceNavigationProgressID: sourceNavigationProgressID
        )
        return true
    }

    enum ReaderModeRoute: String {
        case localHTML = "swiftFinalLoad"
        case capturedReadability = "webviewReadability"
        case unavailable = "unavailable"
    }

    struct ReaderModeRouteDecision {
        let route: ReaderModeRoute
        let prefetchedContent: (any ReaderContentProtocol)?
        let prefetchedLocalHTML: String?
    }
    
    func isReaderModeLoadPending(content: any ReaderContentProtocol) -> Bool {
        return !isReaderMode && content.isReaderModeAvailable && content.isReaderModeByDefault
    }
    
    @MainActor
    func resolveReaderModeRoute(readerContent: ReaderContent) async -> ReaderModeRoute {
        await resolveReaderModeRouteDecision(readerContent: readerContent).route
    }

    @MainActor
    func readerModeContentIsCurrent(
        _ content: any ReaderContentProtocol,
        readerContent: ReaderContent
    ) -> Bool {
        guard !content.isInvalidated, let current = readerContent.validCachedContent else { return false }
        // A title edit can resolve a new wrapper for the captured Realm row.
        // Never admit a different store or a deleted-and-recreated primary key.
        return content === current
            || (content.realm != nil && current.realm != nil && content.isSameObject(as: current))
    }

    @MainActor
    func resolveReaderModeRouteDecision(readerContent: ReaderContent) async -> ReaderModeRouteDecision {
        let activeReaderFileManager = readerFileManager ?? .shared
        let unavailable = ReaderModeRouteDecision(route: .unavailable, prefetchedContent: nil, prefetchedLocalHTML: nil)
        let initialContent = readerContent.content
        let initialURL = readerContent.pageURL
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        let ownsRoute = {
            !Task.isCancelled && selectionIsCurrent()
                && urlsMatchWithoutHashForHotfix(initialURL, readerContent.pageURL)
                && (initialContent.map { self.readerModeContentIsCurrent($0, readerContent: readerContent) } ?? true)
                && initialContent?.isInvalidated != true
        }
        if let content = try? await readerContent.getContent(),
           content.rssContainsFullContent,
           !content.isReaderModeByDefault {
            if let html = try? await locallyRetrievableReaderHTML(
                for: content,
                readerFileManager: activeReaderFileManager,
                loadHTML: readerLocalHTMLLoader
            ),
               !html.isEmpty {
                guard ownsRoute() else { return unavailable }
                if !looksLikeStaleCachedCanonicalReadabilityHTML(html, url: content.url) {
                    return ReaderModeRouteDecision(
                        route: .localHTML,
                        prefetchedContent: content,
                        prefetchedLocalHTML: html
                    )
                }
            }
        }
        guard ownsRoute() else { return unavailable }
        if let readabilityContent, !readabilityContent.isEmpty {
            let contentURL = readerContent.pageURL
            if !looksLikeStaleCachedCanonicalReadabilityHTML(readabilityContent, url: contentURL) {
                return ReaderModeRouteDecision(
                    route: .capturedReadability,
                    prefetchedContent: nil,
                    prefetchedLocalHTML: nil
                )
            }
        }
        if let content = try? await readerContent.getContent(),
           let html = try? await locallyRetrievableReaderHTML(
                for: content,
                readerFileManager: activeReaderFileManager,
                loadHTML: readerLocalHTMLLoader
           ),
           !html.isEmpty {
            guard ownsRoute() else { return unavailable }
            if !looksLikeStaleCachedCanonicalReadabilityHTML(html, url: content.url) {
                return ReaderModeRouteDecision(
                    route: .localHTML,
                    prefetchedContent: content,
                    prefetchedLocalHTML: html
                )
            }
        }
        return unavailable
    }

    @MainActor
    func readerModeRouteForTesting(readerContent: ReaderContent) async -> String {
        await resolveReaderModeRoute(readerContent: readerContent).rawValue
    }

    @MainActor
    func readerContentRenderSnapshot(readerContent: ReaderContent) async throws -> ReaderContentRenderSnapshot? {
        guard let content = try await readerContent.getContent() else {
            return nil
        }
        return ReaderContentRenderSnapshot(content: content)
    }
    
    @MainActor
    public func showReaderView(readerContent: ReaderContent, scriptCaller: WebViewScriptCaller) {
        guard let navigator else {
            let contentURL = readerContent.pageURL
            cancelReaderModeLoad(
                for: contentURL,
                readerContent: readerContent
            )
            return
        }
        showReaderView(
            readerContent: readerContent,
            scriptCaller: scriptCaller,
            navigator: navigator
        )
    }

    @MainActor
    func showReaderView(
        readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        preparedSnippetSnapshot: ReaderContentRenderSnapshot? = nil,
        sourceNavigationProgressID: UUID? = nil
    ) {
        let contentURL = readerContent.pageURL
        let cachedReadabilityContent = readabilityContent
        let cachedContainerSelector = readabilityContainerSelector
        let cachedContainerFrameInfo = readabilityContainerFrameInfo
        let renderBinding = scriptCaller.currentJavaScriptBindingToken
        let requiresOriginalFrameBinding = cachedContainerFrameInfo?.isMainFrame == false
        let initialContent = readerContent.content
        let storage = ReaderContentLoader.ReaderModePropagationStorage()
        let capturedPropagation = initialContent.map { storage.capturingPrimary($0) } ?? storage
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        let processingAccount = readerAccountSessionAccess.map(ReaderModeProcessingAccount.init(access:))
        guard processingAccount?.isCurrent != false else {
            readerContent.isRenderingReaderHTML = false
            return
        }
        let accountSession = processingAccount?.snapshot
        let accountBoundaryID = processingAccount?.access.boundaryID
        let originatingContentIsCurrent = { @MainActor [weak self, weak readerContent] in
            guard let self, let readerContent else { return false }
            return self.readerAccountSessionAccess?.snapshot == accountSession
                && self.readerAccountSessionAccess?.boundaryID == accountBoundaryID
                && selectionIsCurrent()
                && urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL)
                && (initialContent.map { self.readerModeContentIsCurrent($0, readerContent: readerContent) } ?? true)
                && initialContent?.isInvalidated != true
                && (!requiresOriginalFrameBinding
                    || scriptCaller.currentJavaScriptBindingToken == renderBinding)
        }
        let publicationDateLoader = readerPublicationDateLoader
        beginReaderModeLoad(for: contentURL)
        startRenderTaskIfNeeded(
            for: contentURL,
            originatingContentIsCurrent: originatingContentIsCurrent,
            // A new request cannot reuse another document's suspended work.
            // Dispatched HTML retains its existing completed-document handoff.
            documentBindingIsCurrent: { scriptCaller.currentJavaScriptBindingToken == renderBinding },
            scriptCaller: scriptCaller,
            processingAccount: processingAccount,
            sourceNavigationProgressID: sourceNavigationProgressID
        ) { [weak self] generation in
            guard let self else { return }
            guard await self.isCurrentRender(for: contentURL, generation: generation) else {
                return
            }
            guard await originatingContentIsCurrent() else { return }
            let routeDecision = await self.resolveReaderModeRouteDecision(readerContent: readerContent)
            ReaderArticleRenderTrace.record("Reader Render Route Resolved", url: contentURL, generation: generation)
            ReaderSnippetFinalDocumentDiagnostics.record("route.\(routeDecision.route.rawValue)", contentURL: contentURL, generation: generation)
            guard await self.isCurrentRender(for: contentURL, generation: generation) else {
                return
            }
            guard await originatingContentIsCurrent() else { return }
            switch routeDecision.route {
            case .localHTML:
                await self.showReaderViewUsingSwiftProcessing(
                    readerContent: readerContent,
                    scriptCaller: scriptCaller,
                    navigator: navigator,
                    renderURL: contentURL,
                    renderGeneration: generation,
                    renderBinding: renderBinding,
                    propagationStorage: capturedPropagation,
                    prefetchedContent: routeDecision.prefetchedContent,
                    prefetchedLocalHTML: routeDecision.prefetchedLocalHTML,
                    selectionIsCurrent: selectionIsCurrent,
                    originatingContentIsCurrent: originatingContentIsCurrent,
                    sourceNavigationProgressID: sourceNavigationProgressID
                )
            case .capturedReadability:
                guard let cachedReadabilityContent else {
                    await self.cancelReaderModeLoad(
                        for: contentURL,
                        ifOwnedBy: generation,
                        readerContent: readerContent,
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                    return
                }
                do {
                    let contentSnapshot = try await self.readerContentRenderSnapshot(readerContent: readerContent)
                    guard await self.isCurrentRender(for: contentURL, generation: generation),
                          await originatingContentIsCurrent() else {
                        return
                    }
                    let resolvedReadabilityContent: String?
                    if let preparedSnippetSnapshot, contentSnapshot == preparedSnippetSnapshot {
                        resolvedReadabilityContent = cachedReadabilityContent
                    } else {
                        let publicationDateFallback: String?
                        if cachedReadabilityContent.contains("id=\"reader-publication-date\"") {
                            publicationDateFallback = nil
                        } else if let publicationDateLoader {
                            publicationDateFallback = await publicationDateLoader(contentURL)
                        } else {
                            publicationDateFallback = await readerContentPublicationDateFallback(for: contentURL)
                        }
                        guard await self.isCurrentRender(for: contentURL, generation: generation),
                              await originatingContentIsCurrent() else {
                            return
                        }
                        resolvedReadabilityContent = rebuildCanonicalSnippetReadabilityHTML(
                            html: cachedReadabilityContent,
                            contentURL: contentSnapshot?.url ?? contentURL,
                            fallbackTitle: titleFromReadabilityHTML(cachedReadabilityContent) ?? contentSnapshot?.title,
                            publishedTime: publicationDateFallback,
                            preferredTitle: contentSnapshot?.title,
                            hideReaderTitleOverride: contentSnapshot?.isTitlePrefixOfContent
                        )
                    }
                    guard let resolvedReadabilityContent else {
                        await self.cancelReaderModeLoad(
                            for: contentURL,
                            ifOwnedBy: generation,
                            readerContent: readerContent,
                            originatingContentIsCurrent: originatingContentIsCurrent
                        )
                        return
                    }
                    try await self.showReadabilityContent(
                        readerContent: readerContent,
                        readabilityContent: resolvedReadabilityContent,
                        articleTitleSourceHTML: cachedReadabilityContent,
                        propagationStorage: capturedPropagation,
                        renderToSelector: cachedContainerSelector,
                        in: cachedContainerFrameInfo,
                        scriptCaller: scriptCaller,
                        navigator: navigator,
                        renderURL: contentURL,
                        renderGeneration: generation,
                        renderBinding: renderBinding,
                        selectionIsCurrent: selectionIsCurrent,
                        originatingContentIsCurrent: originatingContentIsCurrent,
                        sourceNavigationProgressID: sourceNavigationProgressID
                    )
                } catch is CancellationError {
                    ReaderArticleRenderTrace.record("Reader Render Cancelled", url: contentURL, generation: generation)
                    await self.cancelReaderModeLoad(
                        for: contentURL,
                        ifOwnedBy: generation,
                        readerContent: readerContent,
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                } catch {
                    print(error)
                    await self.failPreparation(
                        for: contentURL, generation: generation,
                        readerContent: readerContent, scriptCaller: scriptCaller
                    )
                }
            case .unavailable:
                await self.cancelReaderModeLoad(
                    for: contentURL,
                    ifOwnedBy: generation,
                    readerContent: readerContent,
                    originatingContentIsCurrent: originatingContentIsCurrent
                )
            }
        }
    }

    @MainActor
    public func beginSyntheticLoadForCurrentContentIfPossible(
        readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller
    ) async -> Bool {
        let accountSession = readerAccountSessionAccess?.snapshot
        let accountBoundaryID = readerAccountSessionAccess?.boundaryID
        guard let content = try? await readerContent.getContent(),
              !Task.isCancelled,
              readerAccountSessionAccess?.snapshot == accountSession,
              readerAccountSessionAccess?.boundaryID == accountBoundaryID else {
            return false
        }
        guard content.url.isSnippetURL else {
            return false
        }
        guard readerContent.pageURL.matchesReaderURL(content.url) else {
            return false
        }
        showReaderView(readerContent: readerContent, scriptCaller: scriptCaller)
        return true
    }

    @MainActor
    func showReaderViewUsingSwiftProcessing(
        readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        renderURL: URL,
        renderGeneration: UUID,
        renderBinding: WebViewScriptCaller.JavaScriptBindingToken?,
        propagationStorage: ReaderContentLoader.ReaderModePropagationStorage,
        prefetchedContent: (any ReaderContentProtocol)? = nil,
        prefetchedLocalHTML: String? = nil,
        selectionIsCurrent: @escaping @Sendable () -> Bool,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool,
        sourceNavigationProgressID: UUID? = nil
    ) async {
        let contentURL = renderURL
        guard originatingContentIsCurrent(),
              isCurrentRender(for: contentURL, generation: renderGeneration) else {
            return
        }
        guard urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL) else {
            cancelReaderModeLoad(
                for: contentURL,
                ifOwnedBy: renderGeneration,
                readerContent: readerContent,
                originatingContentIsCurrent: originatingContentIsCurrent
            )
            return
        }
        var resolvedContentIsCurrent: (() -> Bool)?
        do {
            let content: any ReaderContentProtocol
            if let prefetchedContent {
                content = prefetchedContent
            } else {
                guard let resolvedContent = try await readerContent.getContent() else {
                    cancelReaderModeLoad(
                        for: contentURL,
                        ifOwnedBy: renderGeneration,
                        readerContent: readerContent,
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                    return
                }
                content = resolvedContent
            }
            guard isCurrentRender(for: contentURL, generation: renderGeneration) else {
                return
            }
            guard readerModeContentIsCurrent(content, readerContent: readerContent) else { return }
            let capturedPropagation = propagationStorage.capturingPrimary(content)
            let resolvedContentURL = content.url
            let meaningfulContentMinChars = max(content.meaningfulContentMinLength, 1)
            let ownsContent = {
                self.isCurrentRender(for: contentURL, generation: renderGeneration)
                    && originatingContentIsCurrent()
                    && selectionIsCurrent()
                    && !content.isInvalidated
                    && self.readerModeContentIsCurrent(content, readerContent: readerContent)
                    && content.url == resolvedContentURL
                    && urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL)
            }
            resolvedContentIsCurrent = ownsContent
            guard ownsContent() else { return }
            onWillLoadReaderContentURL?(resolvedContentURL)
            let activeReaderFileManager = readerFileManager ?? .shared
            let html: String
            if let prefetchedLocalHTML {
                html = prefetchedLocalHTML
            } else {
                guard let resolvedHTML = try await locallyRetrievableReaderHTML(
                    for: content,
                    readerFileManager: activeReaderFileManager,
                    loadHTML: readerLocalHTMLLoader
                ) else {
                    cancelReaderModeLoad(
                        for: contentURL,
                        ifOwnedBy: renderGeneration,
                        readerContent: readerContent,
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                    return
                }
                html = resolvedHTML
            }
            guard ownsContent() else { return }

            let resolvedReadabilityHTML: String?
            ReaderArticleRenderTrace.record("Reader Local Extraction Start", url: contentURL, generation: renderGeneration)
            let alreadyCanonical = hasCanonicalReadabilityMarkup(in: html)
            if alreadyCanonical {
                resolvedReadabilityHTML = rebuildCanonicalStoredReadabilityHTML(
                    html: html,
                    contentURL: resolvedContentURL,
                    content: content
                )
            } else {
                let publicationDateFallback: String?
                if let readerPublicationDateLoader {
                    publicationDateFallback = await readerPublicationDateLoader(resolvedContentURL)
                } else {
                    publicationDateFallback = await readerContentPublicationDateFallback(
                        for: content, renderGeneration: renderGeneration
                    )
                }
                ReaderArticleRenderTrace.record("Reader Publication Date Resolved", url: contentURL, generation: renderGeneration)
                guard ownsContent() else { return }
                let swiftReadability: SwiftReadabilityProcessingOutcome
                if let swiftReadabilityProcessor {
                    if let output = await swiftReadabilityProcessor(
                        html, resolvedContentURL, publicationDateFallback, meaningfulContentMinChars
                    ) {
                        swiftReadability = .success(SwiftReadabilityProcessingResult(outputHTML: output))
                    } else {
                        swiftReadability = .failed
                    }
                } else {
                    swiftReadability = await processReadabilityHTMLInSwift(
                        html: html,
                        url: resolvedContentURL,
                        snippetPublishedTime: publicationDateFallback,
                        meaningfulContentMinChars: meaningfulContentMinChars
                    )
                }
                switch swiftReadability {
                case .success(let result):
                    resolvedReadabilityHTML = result.outputHTML
                case .unavailable, .failed:
                    resolvedReadabilityHTML = nil
                }
            }

            guard ownsContent() else { return }

            ReaderArticleRenderTrace.record("Reader Local Extraction Complete", url: contentURL, generation: renderGeneration)
            if let resolvedReadabilityHTML {
                readabilityContent = resolvedReadabilityHTML
                try await showReadabilityContent(
                    readerContent: readerContent,
                    readabilityContent: resolvedReadabilityHTML,
                    articleTitleSourceHTML: alreadyCanonical ? html : resolvedReadabilityHTML,
                    propagationStorage: capturedPropagation,
                    renderToSelector: nil,
                    in: nil,
                    scriptCaller: scriptCaller,
                    navigator: navigator,
                    renderURL: contentURL,
                    renderGeneration: renderGeneration,
                    renderBinding: renderBinding,
                    selectionIsCurrent: selectionIsCurrent,
                    originatingContentIsCurrent: originatingContentIsCurrent,
                    sourceNavigationProgressID: sourceNavigationProgressID
                )
                return
            }

            readabilityContent = nil
            let directHTML = prepareHTMLForDirectLoad(html)
            guard ownsContent() else { return }
            let displayURL = readerContent.pageURL.canonicalReaderContentURLForHotfix()
            guard navigator.load(
                Data(directHTML.utf8),
                mimeType: "text/html",
                characterEncodingName: "UTF-8",
                baseURL: displayURL,
                progressSourceID: sourceNavigationProgressID
            ) else {
                cancelReaderModeLoad(
                    for: contentURL,
                    ifOwnedBy: renderGeneration,
                    readerContent: readerContent,
                    originatingContentIsCurrent: originatingContentIsCurrent
                )
                return
            }
            ReaderArticleRenderTrace.record("Reader Direct HTML Dispatched", url: contentURL, generation: renderGeneration)
            recordOwnedHTMLDispatch(for: contentURL, generation: renderGeneration) { [weak self, weak readerContent] in
                guard let self, let readerContent else { return false }
                return !content.isInvalidated
                    && urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL)
                    && self.readerModeContentIsCurrent(content, readerContent: readerContent)
            }
        } catch is CancellationError {
            ReaderArticleRenderTrace.record("Reader Render Cancelled", url: contentURL, generation: renderGeneration)
            // Retired work has no authority to clean up a newer selection.
            return
        } catch {
            guard originatingContentIsCurrent(), selectionIsCurrent(), resolvedContentIsCurrent?() ?? true,
                  urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL) else { return }
            print(error)
            failPreparation(
                for: contentURL, generation: renderGeneration,
                readerContent: readerContent, scriptCaller: scriptCaller
            )
        }
    }
    
}
