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
    /// `readerContent` is used to verify current reader state before loading processed `content`
    @MainActor
    internal func showReadabilityContent(
        readerContent: ReaderContent,
        readabilityContent: String,
        articleTitleSourceHTML: String,
        propagationStorage: ReaderContentLoader.ReaderModePropagationStorage,
        renderToSelector: String?,
        in frameInfo: WKFrameInfo?,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        renderURL: URL,
        renderGeneration: UUID,
        renderBinding: WebViewScriptCaller.JavaScriptBindingToken?,
        selectionIsCurrent: @escaping @Sendable () -> Bool,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool,
        sourceNavigationProgressID: UUID? = nil
    ) async throws {
        let requestedURL = renderURL
        guard let active = activeRendersByURL[canonicalRenderKey(requestedURL)],
              active.generation == renderGeneration else { return }
        let frameReplacementHook = readerModeWillReplaceFrameContent
        let frameReplacementBinding = renderBinding
        ReaderSnippetFinalDocumentDiagnostics.record("readability-start", contentURL: requestedURL, generation: renderGeneration)
        guard originatingContentIsCurrent(),
              isCurrentRender(for: requestedURL, generation: renderGeneration) else {
            return
        }
        guard urlsMatchWithoutHashForHotfix(requestedURL, readerContent.pageURL) else {
            cancelReaderModeLoad(
                for: requestedURL,
                ifOwnedBy: renderGeneration,
                readerContent: readerContent,
                originatingContentIsCurrent: originatingContentIsCurrent
            )
            return
        }
        // Keep the selection captured when this render began; a same-URL
        // replacement cannot grant an older HTML payload fresh authority.
        let processingAccount = ReaderModeProcessingAccountContext.account
        let preparedPropagation = readerContent.content.map { propagationStorage.capturingPrimary($0) } ?? propagationStorage
        let resolvedContent: (any ReaderContentProtocol)?
        do {
            resolvedContent = try await readerContent.getContent()
        } catch {
            guard originatingContentIsCurrent(), selectionIsCurrent() else { return }
            throw error
        }
        guard originatingContentIsCurrent(), selectionIsCurrent() else { return }
        guard let content = resolvedContent else {
            print("No content set to show in reader mode")
            cancelReaderModeLoad(
                for: requestedURL,
                ifOwnedBy: renderGeneration,
                readerContent: readerContent,
                originatingContentIsCurrent: originatingContentIsCurrent
            )
            return
        }
        guard isCurrentRender(for: requestedURL, generation: renderGeneration) else {
            return
        }
        guard selectionIsCurrent(), readerModeContentIsCurrent(content, readerContent: readerContent) else { return }
        let url = content.url
        // A render job may remain current while its row is removed or replaced.
        // Keep the original selection and live row while preparing HTML;
        // a fresh wrapper for the same Realm row retains its authority.
        let ownsContent = { @MainActor in
            self.isCurrentRender(for: requestedURL, generation: renderGeneration)
                && originatingContentIsCurrent()
                && selectionIsCurrent()
                && self.readerModeContentIsCurrent(content, readerContent: readerContent)
                && content.url == url
                && url.matchesReaderURL(readerContent.pageURL)
        }
        let usesInternalReaderScheme = (url.absoluteString == "about:blank" ? readerContent.pageURL : url)
            .scheme?.lowercased() == "internal"
        let shouldStoreReaderHTML = !url.isEBookURL
            && !url.isFileURL
            && !url.isNativeReaderView
            && !url.isReaderFileURL
            && (content.content?.isEmpty ?? true)
        let resolvedStoredHTML = shouldStoreReaderHTML ? stripRuntimeReadabilityAssets(from: readabilityContent) : nil
        let capturedPropagation = preparedPropagation.capturingPrimary(content)
        let originalTitle = capturedPropagation.capturedPrimaryTitle ?? content.title
        let repairsArticleTitle = !url.isSnippetURL && !url.isEBookURL && !url.isFileURL
            && !url.isNativeReaderView && !url.isReaderFileURL
        let resolvedTitleIfNeeded: String? = {
            guard !repairsArticleTitle, originalTitle.isEmpty else { return nil }
            return (resolvedStoredHTML ?? content.html)?
                .strippingHTML()
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .first?
                .truncate(36)
        }()
        let titleForDisplay = content.titleForDisplay
        let needsAsyncWrite =
            readerModeMetadataFlagsRequireWrite(for: content)
            || (
                !url.isEBookURL
                && !url.isFileURL
                && !url.isNativeReaderView
                && content.rssContainsFullContent == false
            )
            || (resolvedStoredHTML != nil && content.html != resolvedStoredHTML)
            || (resolvedTitleIfNeeded != nil && content.title != resolvedTitleIfNeeded)

        guard ownsContent() else {
            return
        }
        if needsAsyncWrite {
            ReaderArticleRenderTrace.record("Reader Metadata Write Start", url: url, generation: renderGeneration)
            defer { ReaderArticleRenderTrace.record("Reader Metadata Write End", url: url, generation: renderGeneration) }
            try await content.asyncWrite(
                account: processingAccount.map { ($0.access, $0.snapshot) },
                admittingMutation: selectionIsCurrent
            ) { _, content in
                guard selectionIsCurrent(), !Task.isCancelled else { throw CancellationError() }
                content.isReaderModeByDefault = true
                content.isReaderModeAvailable = false
                content.isReaderModeOfferHidden = false
                if !url.isEBookURL && !url.isFileURL && !url.isNativeReaderView {
                    if let resolvedStoredHTML {
                        content.html = resolvedStoredHTML
                    }
                    if let resolvedTitleIfNeeded, content.title == originalTitle {
                        content.title = resolvedTitleIfNeeded
                    }
                    content.rssContainsFullContent = true
                }
                try content.refreshChangeMetadataThrowing(explicitlyModified: true)
                guard selectionIsCurrent(), !Task.isCancelled else { throw CancellationError() }
            }
        }

        guard ownsContent() else {
            return
        }
        
        if !isReaderMode {
            isReaderMode = true
        }

        let injectEntryImageIntoHeader = content.injectEntryImageIntoHeader
        let imageURLTask = Task { @MainActor () throws -> URL? in
            guard !Task.isCancelled, !content.isInvalidated else { return nil }
            ReaderArticleRenderTrace.record("Reader Image Lookup Start", url: url, generation: renderGeneration)
            defer { ReaderArticleRenderTrace.record("Reader Image Lookup End", url: url, generation: renderGeneration) }
            return try await content.imageURLToDisplay()
        }
        defer { imageURLTask.cancel() }
        let processReadabilityContent = processReadabilityContent
        let processHTMLBytes = processHTMLBytes
        let processHTML = processHTML
        let republishReaderModeRuntimeAuthority = republishReaderModeRuntimeAuthority
        let prefersDirectSnippetReadabilityParse = url.isSnippetURL
            && hasPersistedReaderSegmentMarkup(in: readabilityContent)
        let snippetRawTitle = content.title
        let snippetNeedsClipboardIndicator = content.needsClipboardIndicator
        let hideRedundantSnippetTitle = content.isTitlePrefixOfContent
        let tracksReadingProgress = content.tracksReadingProgress
        let primaryRecordCompoundKey = content.compoundKey
        let primaryRecordClassName = content.objectSchema.className
        
        try await { @ReaderViewModelActor [weak self] in
            guard let self,
                  await ownsContent() else {
                return
            }
            var doc: SwiftSoup.Document?
            ReaderArticleRenderTrace.record("Reader HTML Processor Start", url: url, generation: renderGeneration)
            if let processReadabilityContent, !prefersDirectSnippetReadabilityParse {
                doc = try await ReaderModeRawHTMLDataNodeContext.$allowsRawDataNodes.withValue(processHTMLBytes != nil) {
                    try await processReadabilityContent(
                        readabilityContent,
                        url,
                        nil,
                        false,
                        tracksReadingProgress,
                        nil,
                        { doc in
                            do {
                                return try await preprocessWebContentForReaderMode(
                                    doc: doc,
                                    url: url,
                                    fallbackTitle: titleForDisplay
                                )
                            } catch {
                                print(error)
                                return doc
                            }
                        }
                    )
                }
            } else {
                let isXML = readabilityContent.hasPrefix("<?xml") || readabilityContent.hasPrefix("<?XML") // TODO: Case insensitive
                let parser = isXML ? SwiftSoup.Parser.xmlParser() : SwiftSoup.Parser.htmlParser()
                doc = try SwiftSoup.parse(readabilityContent, url.absoluteString, parser)
                doc?.outputSettings().prettyPrint(pretty: false).syntax(syntax: isXML ? .xml : .html)
                doc?.outputSettings().charset(.utf8)
                if isXML {
                    doc?.outputSettings().escapeMode(.xhtml)
                }
            }

            guard await ownsContent() else {
                return
            }

            guard var doc else {
                print("Error: Unexpectedly failed to receive doc")
                await self.cancelReaderModeLoad(
                    for: requestedURL,
                    ifOwnedBy: renderGeneration,
                    readerContent: readerContent,
                    originatingContentIsCurrent: originatingContentIsCurrent
                )
                return
            }
            ReaderArticleRenderTrace.record("Reader HTML Processor Complete", url: url, generation: renderGeneration)
            ReaderSnippetFinalDocumentDiagnostics.record("readability-returned", contentURL: requestedURL, generation: renderGeneration)
            if prefersDirectSnippetReadabilityParse {
                doc = try await ReaderModeRawHTMLDataNodeContext.$allowsRawDataNodes.withValue(processHTMLBytes != nil) {
                    try await processPersistedSnippetWithCurrentReadabilityProcessor(
                        document: doc,
                        readabilityContent: readabilityContent,
                        url: url,
                        tracksReadingProgress: tracksReadingProgress,
                        processReadabilityContent: processReadabilityContent,
                        republishReaderModeRuntimeAuthority: republishReaderModeRuntimeAuthority,
                        preprocessDoc: { doc in
                            do {
                                return try await preprocessWebContentForReaderMode(
                                    doc: doc,
                                    url: url,
                                    fallbackTitle: titleForDisplay
                                )
                            } catch {
                                print(error)
                                return doc
                            }
                        }
                    )
                }
                guard await ownsContent() else {
                    return
                }
            }
            let derivedTitle = url.isSnippetURL ? nil : titleFromReadabilityDocument(doc)
            let imageURLToDisplay = try await imageURLTask.value
            guard await ownsContent() else {
                return
            }
            try await processForReaderMode(
                doc: doc,
                url: url,
                contentSectionLocationIdentifier: nil,
                isEBook: false,
                isCacheWarmer: false,
                defaultTitle: titleForDisplay,
                imageURL: imageURLToDisplay,
                injectEntryImageIntoHeader: injectEntryImageIntoHeader,
                defaultFontSize: defaultFontSize ?? 21
            )
            guard await ownsContent() else {
                return
            }
            normalizeReadabilityBodyOrder(doc)
            if url.isSnippetURL {
                let cleanedSnippetTitle = ReaderContentLoader.resolvedDisplayTitle(
                    snippetRawTitle,
                    needsClipboardIndicator: snippetNeedsClipboardIndicator
                )
                try? updateSnippetReaderTitleIfNeeded(in: doc, title: cleanedSnippetTitle)
                if let body = doc.body() {
                    let existingClassNames = ((try? body.className()) ?? "")
                        .split(separator: " ")
                        .map(String.init)
                    var classNames = existingClassNames.filter { !$0.isEmpty }
                    if !classNames.contains("readability-mode") {
                        classNames.insert("readability-mode", at: 0)
                    }
                    let suppressionClass = ReaderContentLoader.snippetReaderTitleSuppressionBodyClass
                    classNames.removeAll { $0 == suppressionClass }
                    if hideRedundantSnippetTitle {
                        classNames.append(suppressionClass)
                    }
                    try? body.attr("class", classNames.joined(separator: " "))
                }
            }

            let processedIsEbook = ((try? doc.body()?.attr("data-is-ebook")) ?? "") == "true"
            let shouldInjectProcessedStyles = !(processedIsEbook && readerModeDisableInjectedStylingForEbookLayoutDiagnosis)
            let processedBodyClasses = (try? doc.body()?.className()) ?? ""
            let processedBodyClassesForFrameInjection: String = {
                let trimmed = processedBodyClasses.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "readability-mode" : trimmed
            }()
            let processedStyleTextForFrameInjection: String = {
                guard shouldInjectProcessedStyles else {
                    return ""
                }
                guard let styleElement = try? doc.getElementById("swiftuiwebview-readability-styles"),
                      let styleHTML = try? styleElement.html() else {
                    return readerModeReadabilityCSS
                }
                return styleHTML.isEmpty ? readerModeReadabilityCSS : styleHTML
            }()
            if await shouldUseDeferredSharedReaderFontGate(for: url) {
                try? upsertDeferredSharedReaderFontGate(in: doc)
            }

            markReaderRenderReady(
                in: doc,
                renderGeneration: frameInfo?.isMainFrame == false ? nil : renderGeneration
            )
            if frameInfo?.isMainFrame != false, await shouldGateManagedReaderFontFirstPaint(for: url) {
                try? armManagedReaderFontFirstPaint(in: doc)
            }

            let expectedNativeContentFingerprint =
                (try? doc.body()?.attr("data-mnb-native-sidecar-content-fingerprint")) ?? ""
            let nativeBodyBootstrapAttributes: [String: String] = Dictionary(
                uniqueKeysWithValues: [
                    "data-mnb-reading-progress-enabled",
                    "data-mnb-tracking-enabled",
                ].compactMap { name -> (String, String)? in
                    guard let body = doc.body(), (try? body.hasAttr(name)) == true,
                          let value = try? body.attr(name) else { return nil }
                    return (name, value)
                }
            )
            let serializedHTMLBytes = try doc.outerHtmlUTF8ReusingSourceOutsideBody()

            var transformedHTMLBytes = serializedHTMLBytes
            var transformedHTMLString: String?
            if let processHTMLBytes {
                transformedHTMLBytes = await processHTMLBytes(
                    transformedHTMLBytes,
                    false
                )
                guard await ownsContent() else {
                    return
                }
            }
            if let processHTML {
                let serializedHTML = String(decoding: transformedHTMLBytes, as: UTF8.self)
                let processedHTML = await processHTML(
                    serializedHTML,
                    false
                )
                transformedHTMLString = processedHTML
                transformedHTMLBytes = Array(processedHTML.utf8)
                guard await ownsContent() else {
                    return
                }
            }

            if usesInternalReaderScheme,
               frameInfo?.isMainFrame != false {
                transformedHTMLBytes = Array(externalizingCanonicalReaderSegmentSidecar(
                    in: transformedHTMLBytes,
                    scheme: .internalReader
                ).documentHTML)
            }

            ReaderSnippetFinalDocumentDiagnostics.emitIfEnabled(
                htmlBytes: transformedHTMLBytes,
                contentURL: url
            )

            let transformedContentForFrameInjection: String?
            let transformedBodyClassesForFrameInjection: String?
            let transformedStyleTextForFrameInjection: String?
            if let frameInfo, !frameInfo.isMainFrame {
                let transformedContent = transformedHTMLString ?? String(decoding: transformedHTMLBytes, as: UTF8.self)
                transformedContentForFrameInjection = transformedContent
                if processHTML == nil {
                    transformedBodyClassesForFrameInjection = processedBodyClassesForFrameInjection
                    transformedStyleTextForFrameInjection = processedStyleTextForFrameInjection
                } else {
                    let transformedDocument = try? SwiftSoup.parse(transformedContent)
                    let transformedBodyClasses = {
                        guard let transformedDocument,
                              let bodyElement = transformedDocument.body(),
                              let bodyClassNames = try? bodyElement.className() else {
                            return processedBodyClassesForFrameInjection
                        }
                        let trimmed = bodyClassNames.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? "readability-mode" : trimmed
                    }()
                    let transformedStyleText = {
                        guard shouldInjectProcessedStyles else {
                            return ""
                        }
                        guard let transformedDocument,
                              let styleElement = try? transformedDocument.getElementById("swiftuiwebview-readability-styles"),
                              let styleHTML = try? styleElement.html() else {
                            return processedStyleTextForFrameInjection
                        }
                        return styleHTML.isEmpty ? processedStyleTextForFrameInjection : styleHTML
                    }()
                    transformedBodyClassesForFrameInjection = transformedBodyClasses
                    transformedStyleTextForFrameInjection = transformedStyleText
                }
            } else {
                transformedContentForFrameInjection = nil
                transformedBodyClassesForFrameInjection = nil
                transformedStyleTextForFrameInjection = nil
            }
            let transformedHTMLData = Data(transformedHTMLBytes)
            try await { @MainActor in
                guard ownsContent() else {
                    return
                }
                guard url.matchesReaderURL(readerContent.pageURL) else {
                    cancelReaderModeLoad(
                        for: requestedURL,
                        ifOwnedBy: renderGeneration,
                        readerContent: readerContent,
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                    return
                }
                if let frameInfo = frameInfo, !frameInfo.isMainFrame {
                    let transformedContent = transformedContentForFrameInjection ?? ""
                    let transformedBodyClasses = transformedBodyClassesForFrameInjection ?? "readability-mode"
                    let transformedStyleText = shouldInjectProcessedStyles
                        ? (transformedStyleTextForFrameInjection ?? "")
                        : ""
                    var requiredReplacementBinding: WebViewScriptCaller.JavaScriptBindingToken?
                    var preparedReplacement: ReaderModeFrameContentReplacement?
                    if let frameReplacementHook {
                        guard let frameReplacementBinding,
                              scriptCaller.currentJavaScriptBindingToken == frameReplacementBinding,
                              let frameURL = frameInfo.request.url else {
                            cancelReaderModeLoad(for: requestedURL,
                                ifOwnedBy: renderGeneration, readerContent: readerContent,
                                originatingContentIsCurrent: originatingContentIsCurrent)
                            return
                        }
                        let replacement = await frameReplacementHook(
                            scriptCaller, frameReplacementBinding, frameInfo, url, frameURL,
                            expectedNativeContentFingerprint
                        )
                        // The handoff can suspend into WebKit or withdraw this
                        // render. Its original job, content and binding still
                        // own the subsequent in-place DOM effect.
                        guard ownsContent(),
                              isCurrentRender(for: requestedURL, generation: renderGeneration),
                              url.matchesReaderURL(readerContent.pageURL),
                              scriptCaller.currentJavaScriptBindingToken == frameReplacementBinding
                        else {
                            cancelReaderModeLoad(for: requestedURL,
                                ifOwnedBy: renderGeneration, readerContent: readerContent,
                                originatingContentIsCurrent: originatingContentIsCurrent)
                            return
                        }
                        guard let replacement else {
                            cancelReaderModeLoad(for: requestedURL,
                                ifOwnedBy: renderGeneration, readerContent: readerContent,
                                originatingContentIsCurrent: originatingContentIsCurrent)
                            return
                        }
                        requiredReplacementBinding = frameReplacementBinding
                        preparedReplacement = replacement
                    }
                    let replacementScript = readerModeFrameContentReplacementDOMScript
                    let readerModeInitializationScript = """
                        if (readerModeScript) {
                            try {
                                new Function(readerModeScript)()
                            } catch (error) {
                                console.error(error)
                            }
                        }
                        """
                    var replacementArguments: [String: any Sendable] = [
                        "renderToSelector": renderToSelector ?? "",
                        "html": transformedContent,
                        "css": transformedStyleText,
                        "bodyClassNames": transformedBodyClasses,
                        "readerModeScript": Readability.shared.scripts,
                        "requireReplacementRoot": false,
                    ]
                    if let preparedReplacement, let requiredReplacementBinding {
                        replacementArguments["requireReplacementRoot"] = true
                        replacementArguments["expectedNativeContentFingerprint"] = expectedNativeContentFingerprint
                        replacementArguments["nativeBodyBootstrapAttributes"] = nativeBodyBootstrapAttributes
                        let replaced = try await preparedReplacement(
                            replacementScript + "\nreturn true;", replacementArguments
                        )
                        guard replaced, ownsContent(),
                              isCurrentRender(for: requestedURL, generation: renderGeneration),
                              url.matchesReaderURL(readerContent.pageURL),
                              scriptCaller.currentJavaScriptBindingToken == requiredReplacementBinding
                        else {
                            cancelReaderModeLoad(for: requestedURL,
                                ifOwnedBy: renderGeneration, readerContent: readerContent,
                                originatingContentIsCurrent: originatingContentIsCurrent)
                            return
                        }
                        // Native phase and DOM replacement commit together.
                        // Initialize page-world globals only for that successful
                        // original replacement, never in the native content world.
                        _ = try await scriptCaller.evaluateJavaScript(
                            readerModeInitializationScript,
                            arguments: ["readerModeScript": Readability.shared.scripts],
                            in: frameInfo, requiring: requiredReplacementBinding)
                    } else {
                        guard let frameReplacementBinding,
                              scriptCaller.currentJavaScriptBindingToken == frameReplacementBinding else {
                            throw CancellationError()
                        }
                        _ = try await scriptCaller.evaluateJavaScript(
                            replacementScript + "\n" + readerModeInitializationScript,
                            arguments: replacementArguments, in: frameInfo,
                            requiring: frameReplacementBinding)
                    }
                    guard ownsContent(), isCurrentRender(
                        for: requestedURL,
                        generation: renderGeneration
                    ) else {
                        return
                    }
                    markReaderModeLoadComplete(for: url, ifOwnedBy: renderGeneration)
                } else {
                    guard ownsContent() else {
                        return
                    }
                    // The row keeps its stable backing identity, while the
                    // mounted location may carry a requested or newer anchor.
                    let displayURL = readerContent.pageURL.canonicalReaderContentURLForHotfix()
                    let expectationReceipt = publishSyntheticReaderLoaderExpectation(for: displayURL)
                    // Publishing the expectation can synchronously reenter.
                    // Revalidate before granting handoff or loading any bytes.
                    guard ownsContent() else {
                        clearSyntheticReaderLoaderExpectation(ifOwnedBy: expectationReceipt)
                        retireRender(forKey: canonicalRenderKey(requestedURL), ifOwnedBy: renderGeneration)
                        return
                    }
                    guard let issued = navigator.loadPreparedData(
                        transformedHTMLData,
                        mimeType: "text/html",
                        characterEncodingName: "UTF-8",
                        baseURL: displayURL,
                        progressSourceID: sourceNavigationProgressID
                    ) else {
                        clearSyntheticReaderLoaderExpectation(ifOwnedBy: expectationReceipt)
                        cancelReaderModeLoad(for: requestedURL, ifOwnedBy: renderGeneration,
                            readerContent: readerContent, originatingContentIsCurrent: originatingContentIsCurrent)
                        return
                    }
                    recordOwnedHTMLDispatch(for: requestedURL, generation: renderGeneration) { [weak self, weak readerContent] in
                        guard let self, let readerContent else { return false }
                        return !content.isInvalidated
                            && urlsMatchWithoutHashForHotfix(requestedURL, readerContent.pageURL)
                            && self.readerModeContentIsCurrent(content, readerContent: readerContent)
                    }
                    ReaderArticleRenderTrace.record("Reader HTML Dispatched", url: url, generation: renderGeneration)
                    ReaderSnippetFinalDocumentDiagnostics.record("html-dispatch", contentURL: requestedURL, generation: renderGeneration)
                    expectedSyntheticReaderNavigation = PreparedReaderNavigation(
                        navigator: navigator, intent: issued, url: displayURL
                    )
#if DEBUG
                    if let readerDocumentDispatchedForTesting {
                        await readerDocumentDispatchedForTesting()
                    }
#endif
                }
                // Repair saved article titles and update other copies after
                // dispatch, so storage discovery never delays the render.
                guard !url.isSnippetURL, originatingContentIsCurrent(), selectionIsCurrent(),
                      !Task.isCancelled else { return }
                let propagationTask = Task(priority: .utility) { @ReaderViewModelActor in
                    do {
                        try await propagateReaderModeDefaults(
                            for: url,
                            primaryKey: primaryRecordCompoundKey,
                            primaryClassName: primaryRecordClassName,
                            storage: capturedPropagation,
                            readabilityHTML: readabilityContent,
                            fallbackTitle: titleForDisplay,
                            derivedTitle: derivedTitle,
                            originalTitle: originalTitle,
                            articleTitleSourceHTML: repairsArticleTitle ? articleTitleSourceHTML : nil,
                            processingAccount: processingAccount,
                            permitsCommit: selectionIsCurrent
                        )
                    } catch is CancellationError {
                        // A replacement selection or account owns later writes.
                    } catch {
                        print("Reader metadata propagation failed: \(error.localizedDescription)")
                    }
                }
#if DEBUG
                readerModePropagationTaskScheduledForTesting?(propagationTask)
#else
                _ = propagationTask
#endif
            }()
        }()

    }

    @ReaderViewModelActor
    func processReadabilityHTMLInSwift(
        html: String,
        url: URL,
        snippetPublishedTime: String? = nil,
        meaningfulContentMinChars: Int
    ) async -> SwiftReadabilityProcessingOutcome {
        guard canHaveReadabilityContent(for: url) else {
            return .unavailable
        }

        let normalizedHTML = ensureReadabilityBodyExists(html)
        if url.isSnippetURL {
            if let snippetHTML = buildSnippetCanonicalReadabilityHTML(
                html: normalizedHTML,
                contentURL: url,
                fallbackTitle: titleFromReadabilityHTML(normalizedHTML),
                publishedTime: snippetPublishedTime
            ) {
                return .success(SwiftReadabilityProcessingResult(outputHTML: snippetHTML))
            }
        }
        let options = SwiftReadability.ReadabilityOptions(
            charThreshold: max(meaningfulContentMinChars, 1),
            classesToPreserve: readabilityClassesToPreserve
        )
        let parser = SwiftReadability.Readability(
            html: normalizedHTML,
            url: url,
            options: options
        )
        guard let result = try? parser.parse() else {
            if url.isSnippetURL,
               let snippetHTML = buildSnippetCanonicalReadabilityHTML(
                    html: normalizedHTML,
                    contentURL: url,
                    fallbackTitle: titleFromReadabilityHTML(normalizedHTML),
                    publishedTime: snippetPublishedTime
               ) {
                return .success(SwiftReadabilityProcessingResult(outputHTML: snippetHTML))
            }
            return .failed
        }
        let rawContent = stripTemplateTagsForReadability(result.content)
        guard !rawContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed
        }

        let resolvedPublishedTime = trimmedNonEmptyReadabilityText(result.publishedTime)
            ?? trimmedNonEmptyReadabilityText(snippetPublishedTime)
        let outputHTML = buildCanonicalReadabilityHTML(
            title: stripTemplateTagsForReadability(result.title ?? ""),
            byline: stripTemplateTagsForReadability(result.byline ?? ""),
            publishedTime: resolvedPublishedTime,
            content: rawContent,
            contentURL: url
        )
        return .success(SwiftReadabilityProcessingResult(outputHTML: outputHTML))
    }
    
    @MainActor
    public func onNavigationCommitted(
        readerContent: ReaderContent,
        newState: WebViewState,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        sourceNavigationProgressID: UUID? = nil,
        onProgressSourceTransferred: @MainActor () -> Void = {}
    ) async throws {
        try await handleNavigationCommitted(readerContent: readerContent, newState: newState,
                                            scriptCaller: scriptCaller, navigator: navigator,
                                            isSameDocumentNavigation: false,
                                            sourceNavigationProgressID: sourceNavigationProgressID,
                                            onProgressSourceTransferred: onProgressSourceTransferred)
    }

    @MainActor
    func onSameDocumentURLChanged(
        readerContent: ReaderContent,
        newState: WebViewState,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator
    ) async throws {
        try await handleNavigationCommitted(readerContent: readerContent, newState: newState,
                                            scriptCaller: scriptCaller, navigator: navigator,
                                            isSameDocumentNavigation: true,
                                            sourceNavigationProgressID: nil,
                                            onProgressSourceTransferred: {})
    }

    @MainActor
    func handleNavigationCommitted(
        readerContent: ReaderContent,
        newState: WebViewState,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        isSameDocumentNavigation: Bool,
        sourceNavigationProgressID: UUID?,
        onProgressSourceTransferred: @MainActor () -> Void
    ) async throws {
        ReaderSnippetFinalDocumentDiagnostics.record("commit-start", contentURL: newState.pageURL)
        // A cancelled or retired callback has no authority to clear the
        // successor's captured HTML, frame, or loading state.
        try Task.checkCancellation()
        guard readerContent.pageURL.matchesReaderURL(newState.pageURL) else { throw CancellationError() }
        let content = readerContent.validCachedContent
        if let content, !content.url.matchesReaderURL(newState.pageURL) {
            print("URL mismatch in ReaderModeViewModel onNavigationCommitted", content.url, newState.pageURL)
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard let content else {
            readabilityContainerFrameInfo = nil
            readabilityContent = nil
            readabilityContainerSelector = nil
            print("No content to display in ReaderModeViewModel onNavigationCommitted")
            cancelReaderModeLoad(
                for: newState.pageURL,
                readerContent: readerContent
            )
            return
        }
        try Task.checkCancellation()
        
        if preparationFailure != nil, preparationFailureIsCurrent?() != true {
            clearPreparationFailure()
        }
        let committedURL = content.url
        let navigationBindingToken = scriptCaller.currentJavaScriptBindingToken
        let accountSession = readerAccountSessionAccess?.snapshot
        let accountBoundaryID = readerAccountSessionAccess?.boundaryID
        let requireCurrentDocument = { @MainActor in
            try Task.checkCancellation()
            if let sourceNavigationProgressID,
               !navigator.canContinueReaderModeNavigation(from: sourceNavigationProgressID) {
                throw CancellationError()
            }
            guard self.readerAccountSessionAccess?.snapshot == accountSession,
                  self.readerAccountSessionAccess?.boundaryID == accountBoundaryID,
                  !content.isInvalidated,
                  let currentContent = readerContent.validCachedContent,
                  // Match ReaderContent's selection ownership: a new cached
                  // wrapper does not inherit a suspended callback's authority.
                  content === currentContent,
                  currentContent.url.matchesReaderURL(committedURL),
                  readerContent.pageURL.matchesReaderURL(committedURL),
                  self.ownsReaderDocumentBinding(navigationBindingToken, scriptCaller: scriptCaller) else {
                throw CancellationError()
            }
        }
        try Task.checkCancellation()

        // A hash-only change within an already rendered Reader document is
        // just a location update. Preserve its completed render and cached
        // readability state; there is no replacement document to initialize.
        let canonicalNavigationURL = newState.pageURL.canonicalReaderContentURLForHotfix()
        if isSameDocumentNavigation,
           isReaderMode,
           hasRenderedReadabilityContent,
           urlsMatchWithoutHashForHotfix(canonicalNavigationURL, committedURL),
           lastRenderedURL?.matchesReaderURL(committedURL) == true {
            return
        }

        if Self.shouldInjectSharedFontForCommittedNavigation(at: newState.pageURL) {
            ReaderArticleRenderTrace.record("Reader Commit Font Start", url: newState.pageURL)
            ReaderSnippetFinalDocumentDiagnostics.record("font-injection-start", contentURL: newState.pageURL)
            await injectSharedFontIfNeeded(
                scriptCaller: scriptCaller,
                pageURL: committedURL,
                requiring: navigationBindingToken
            )
            ReaderArticleRenderTrace.record("Reader Commit Font End", url: newState.pageURL)
            try requireCurrentDocument()
            ReaderSnippetFinalDocumentDiagnostics.record("font-injection-returned", contentURL: newState.pageURL)
            if scriptCaller.hasAsyncCaller {
                do {
                    _ = try await evaluateReaderDocumentJavaScript(
                        "window.paginationTrackingBookKey = bookKey;",
                        arguments: ["bookKey": newState.pageURL.absoluteString],
                        duplicateInMultiTargetFrames: true,
                        scriptCaller: scriptCaller,
                        requiring: navigationBindingToken
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                }
            }
        }
        try requireCurrentDocument()

        if consumeSyntheticReaderLoaderExpectationIfNeeded(for: newState.pageURL)
            || (!isSameDocumentNavigation && isIssuedPreparedReaderDocument(for: newState.pageURL, navigator: navigator)) {
            return
        }

        // Retire a replaced preparation without withdrawing a dispatched HTML
        // handoff, whose readiness belongs to the newly mounted document.
        let renderKey = canonicalRenderKey(newState.pageURL)
        if let render = activeRendersByURL[renderKey],
           !render.hasDispatchedHTML, !render.originatingContentIsCurrent() {
            retireRender(forKey: renderKey, ifOwnedBy: render.generation)
        }

        // The processed document commits as a second navigation. Its canonical
        // readability state still belongs to this load and must survive that
        // callback; reset only when processing a different, live document.
        readabilityContainerFrameInfo = nil
        readabilityContent = nil
        readabilityContainerSelector = nil

        // FIXME: Mokuro? check plugins thing for reader mode url instead of hardcoding methods here
        let isReaderModeVerified = content.isReaderModeByDefault
        try Task.checkCancellation()
        
        if isReaderMode != isReaderModeVerified && !newState.pageURL.isEBookURL {
            withAnimation {
                readerModeLoading(isReaderModeVerified)
                isReaderMode = isReaderModeVerified // Reset and confirm via JS later
            }
            try Task.checkCancellation()
        }
        
        if newState.pageURL.isReaderURLLoaderURL {
            let duplicateLoaderRender = shouldSkipDuplicateLoaderRender(for: committedURL)
            if duplicateLoaderRender.skip {
                return
            }
            let activeReaderFileManager = readerFileManager ?? .shared
            let html: String?
            do {
                ReaderArticleRenderTrace.record("Reader Loader HTML Read Start", url: committedURL)
                defer { ReaderArticleRenderTrace.record("Reader Loader HTML Read End", url: committedURL) }
                html = try await content.htmlToDisplay(readerFileManager: activeReaderFileManager)
            } catch {
                // A late read failure has no authority to trigger the caller's
                // current-page cleanup after this selection has been retired.
                try requireCurrentDocument()
                throw error
            }
            try requireCurrentDocument()
            if let html {
                var preparedSnippetSnapshot: ReaderContentRenderSnapshot?
                if committedURL.isSnippetURL {
                    let publicationDateFallback: String?
                    if let readerPublicationDateLoader {
                        publicationDateFallback = await readerPublicationDateLoader(committedURL)
                    } else {
                        publicationDateFallback = await readerContentPublicationDateFallback(for: content)
                    }
                    try requireCurrentDocument()
                    let snapshot = ReaderContentRenderSnapshot(content: content)
                    if let preparedHTML = buildSnippetCanonicalReadabilityHTML(
                        html: html,
                        contentURL: committedURL,
                        fallbackTitle: titleFromReadabilityHTML(html) ?? snapshot.title,
                        publishedTime: publicationDateFallback,
                        preferredTitle: snapshot.title,
                        hideReaderTitleOverride: snapshot.isTitlePrefixOfContent
                    ) {
                        readabilityContent = preparedHTML
                        preparedSnippetSnapshot = snapshot
                    } else {
                        readabilityContent = hasCanonicalReadabilityMarkup(in: html) ? html : nil
                    }
                } else if hasCanonicalReadabilityMarkup(in: html) {
                    readabilityContent = html
                } else {
                    readabilityContent = nil
                }
                readerContent.isRenderingReaderHTML = true
                showReaderView(
                    readerContent: readerContent,
                    scriptCaller: scriptCaller,
                    navigator: navigator,
                    preparedSnippetSnapshot: preparedSnippetSnapshot,
                    sourceNavigationProgressID: sourceNavigationProgressID
                )
                if let sourceNavigationProgressID,
                   activeRendersByURL[canonicalRenderKey(committedURL)]?.sourceNavigationProgressID
                    == sourceNavigationProgressID {
                    onProgressSourceTransferred()
                }
            } else {
                navigator.load(URLRequest(url: committedURL))
            }
        }
    }

    nonisolated static func shouldInjectSharedFontForCommittedNavigation(
        at pageURL: URL
    ) -> Bool {
        // This synthetic shell only exists to hand off saved content; the
        // final document gets its own navigation commit and font setup.
        !pageURL.isReaderURLLoaderURL
    }
    
    @MainActor
    public func onNavigationFinished(
        newState: WebViewState,
        scriptCaller: WebViewScriptCaller,
        documentIsCurrent: @MainActor () -> Bool = { true }
    ) async {
        let navigationBindingToken = scriptCaller.currentJavaScriptBindingToken
        let accountSession = readerAccountSessionAccess?.snapshot
        let accountBoundaryID = readerAccountSessionAccess?.boundaryID
        let accountIsCurrent = { @MainActor in
            self.readerAccountSessionAccess?.snapshot == accountSession
                && self.readerAccountSessionAccess?.boundaryID == accountBoundaryID
                && self.renderAccountIsCurrent(for: newState.pageURL)
        }
        guard accountIsCurrent() else { return }
        if !newState.pageURL.isReaderURLLoaderURL {
            await injectSharedFontIfNeeded(
                scriptCaller: scriptCaller,
                pageURL: newState.pageURL,
                requiring: navigationBindingToken
            )
        }
        guard !Task.isCancelled, documentIsCurrent(), accountIsCurrent(),
              ownsReaderDocumentBinding(
                navigationBindingToken,
                scriptCaller: scriptCaller
              ) else {
            return
        }
        if navigationFinishedDeferral(newState: newState) != nil {
            return
        }

        let pendingMatchesPage: Bool = {
            guard let pendingReaderModeURL else { return false }
            let pendingKey = normalizedPendingMatchKey(for: pendingReaderModeURL)
            let pendingLoaderKey = ReaderContentLoader.readerLoaderURL(for: pendingReaderModeURL).flatMap { normalizedPendingMatchKey(for: $0) }
            let pageKey = normalizedPendingMatchKey(for: newState.pageURL)
            let pageLoaderKey = ReaderContentLoader.readerLoaderURL(for: newState.pageURL).flatMap { normalizedPendingMatchKey(for: $0) }
            if let pendingKey, pendingKey == pageKey || pendingKey == pageLoaderKey {
                return true
            }
            if let pendingLoaderKey, pendingLoaderKey == pageKey || pendingLoaderKey == pageLoaderKey {
                return true
            }
            return false
        }()

        if pendingMatchesPage, let pendingReaderModeURL {
            markReaderModeLoadComplete(for: pendingReaderModeURL)
        } else {
            readerModeLoading(false)
        }
        if !newState.pageURL.isReaderURLLoaderURL {
            do {
                let result = try await evaluateReaderDocumentJavaScript(
                    "return document.body?.dataset.isNextLoadInReaderMode === 'true'",
                    scriptCaller: scriptCaller,
                    requiring: navigationBindingToken
                )
                guard !Task.isCancelled, documentIsCurrent(), accountIsCurrent(),
                      ownsReaderDocumentBinding(
                        navigationBindingToken,
                        scriptCaller: scriptCaller
                      ) else {
                    return
                }
                let isNextReaderMode = result as? Bool ?? false
                if !isNextReaderMode {
                    readerModeLoading(false)
                }
            } catch {
                guard !Task.isCancelled, documentIsCurrent(), accountIsCurrent(),
                      ownsReaderDocumentBinding(
                        navigationBindingToken,
                        scriptCaller: scriptCaller
                      ) else {
                    return
                }
                readerModeLoading(false)
            }
        }
    }

    enum NavigationFinishedDeferral {
        case loader
        case synthetic
        case pending
    }

    func navigationFinishedDeferral(newState: WebViewState) -> NavigationFinishedDeferral? {
        guard let pendingReaderModeURL else { return nil }

        if newState.pageURL.isReaderURLLoaderURL {
            let pageMatchesPending = pendingKeysMatch(pendingReaderModeURL, newState.pageURL)
            if !(hasRenderedReadabilityContent && pageMatchesPending) {
                return .loader
            }
        }

        if authoritativeSyntheticReaderLoaderURL != nil {
            let pageURL = newState.pageURL
            let pageMatchesPending = pendingKeysMatch(pendingReaderModeURL, pageURL)
            if hasRenderedReadabilityContent && pageMatchesPending {
                publishSyntheticReaderLoaderExpectation(for: nil)
            } else {
                return .synthetic
            }
        }

        if pendingReaderModeURL.isSnippetURL && !hasRenderedReadabilityContent {
            return .pending
        }

        if !hasRenderedReadabilityContent {
            let pageURL = newState.pageURL
            let pageMatchesPending = pendingKeysMatch(pendingReaderModeURL, pageURL)
            let pageIsRealPendingContent = pageMatchesPending && !pageURL.isReaderURLLoaderURL
            if !pageIsRealPendingContent || authoritativeSyntheticReaderLoaderURL != nil {
                return .pending
            }
        }

        return nil
    }
    
    @MainActor
    public func onNavigationFailed(newState: WebViewState) {
        cancelReaderModeLoad(for: newState.pageURL)
    }
}

#if DEBUG && os(iOS)
/// Mount the real Reader/WebView, overlay and document-ready message handling
/// around controlled HTML. The first processing attempt fails; Retry returns
/// the fixture article through the same rendering entrypoint.
@MainActor
public struct ReaderPreparationRetryUITestHost: View {
    @StateObject private var fixture = ReaderPreparationRetryUITestModel()

    public init() {}

    public var body: some View {
        WithPerceptionTracking {
            ReaderPreparationRetryUITestReader(fixture: fixture)
        }
    }
}

@MainActor
private struct ReaderPreparationRetryUITestReader: View {
    @ObservedObject private var fixture: ReaderPreparationRetryUITestModel
    @ObservedObject private var mode: ReaderModeViewModel
    @ObservedObject private var caller: WebViewScriptCaller
    @ObservedObject private var readerViewModel: ReaderViewModel

    init(fixture: ReaderPreparationRetryUITestModel) {
        // Derive every observed dependency from SwiftUI's retained owner.
        // A reinitialized host must not observe a discarded replacement model.
        _fixture = ObservedObject(wrappedValue: fixture)
        _mode = ObservedObject(wrappedValue: fixture.mode)
        _caller = ObservedObject(wrappedValue: fixture.caller)
        _readerViewModel = ObservedObject(wrappedValue: fixture.viewModel)
    }

    var body: some View {
        WithPerceptionTracking {
            let fixture = fixture
            let hasCaller = caller.hasAsyncCaller
            let renderReady = readerViewModel.state.hasReaderRenderReady
            let isLoading = mode.isReaderModeLoading
            VStack(spacing: 0) {
                Reader(onNavigationFinished: { state in
                    guard let binding = fixture.caller.currentJavaScriptBindingToken else { return }
                    Task { @MainActor in
                        await fixture.startAfterBootstrapFinished(state: state, requiring: binding)
                    }
                })
                .environmentObject(fixture.reader)
                .environmentObject(readerViewModel)
                .environmentObject(mode)
                .environmentObject(caller)
                .environmentObject(fixture.media)
                .environmentObject(fixture.fileManager)
                .environment(\.webViewNavigator, fixture.navigator)
                Text(fixture.report)
                    .font(.caption)
                    .accessibilityIdentifier("ReaderPreparationRetry.Report")
            }
            .task(id: hasCaller) {
                if hasCaller { fixture.bootstrap() }
            }
            .onChange(of: renderReady) { _ in fixture.recordRecoveryIfReady() }
            .onChange(of: isLoading) { _ in fixture.recordRecoveryIfReady() }
        }
    }
}

@MainActor
private final class ReaderPreparationRetryUITestModel: ObservableObject {
    private enum InjectedFailure: Error { case requiredPreparation }
    let mode = ReaderModeViewModel()
    let reader = ReaderContent()
    let viewModel = ReaderViewModel(systemScripts: [])
    let media = ReaderMediaPlayerViewModel()
    let fileManager = ReaderFileManager()
    let navigator = WebViewNavigator()
    let caller = WebViewScriptCaller()
    private let url = URL(string: "reader-file://file/load/ui-test/preparation-retry.txt")!
    private var realm: Realm?
    private var attempts = 0
    private var bootstrapStarted = false
    @Published private(set) var report = "Preparing reader"

    init() {
        let html = "<html><body><div id='reader-content'><p>Recovered reader content.</p></div></body></html>"
        mode.navigator = navigator
        viewModel.navigator = navigator
        viewModel.scriptCaller = caller
        mode.readerLocalHTMLLoader = { _ in html }
        mode.readerPublicationDateLoader = { _ in nil }
        mode.swiftReadabilityProcessor = { _, _, _, _ in html }
        mode.processReadabilityContent = { [weak self] content, _, _, _, _, _, _ in
            let attempt = await MainActor.run {
                guard let self else { return 0 }
                self.attempts += 1
                return self.attempts
            }
            guard attempt > 0 else { throw CancellationError() }
            if attempt == 1 { throw InjectedFailure.requiredPreparation }
            return try SwiftSoup.parse(content)
        }
    }

    func bootstrap() {
        guard !Task.isCancelled, caller.canEvaluateJavaScript, !bootstrapStarted else { return }
        bootstrapStarted = true
        // A bound prewarmed WebView may still have its initial blank navigation
        // in flight. Finish an explicit document before admitting the failure;
        // otherwise that startup commit correctly retires its document owner.
        navigator.loadHTML(
            "<html><body data-reader-retry-bootstrap='ready'></body></html>",
            baseURL: URL(string: "about:blank")!
        )
    }

    func startAfterBootstrapFinished(
        state: WebViewState,
        requiring binding: WebViewScriptCaller.JavaScriptBindingToken
    ) async {
        guard bootstrapStarted, realm == nil, state.pageURL.absoluteString == "about:blank",
              caller.currentJavaScriptBindingToken == binding else { return }
        // Verify this fixture's completed document, including when an older
        // blank finish callback was queued before the explicit load.
        let isBootstrap = try? await caller.evaluateJavaScript(
            "return document.readyState === 'complete' && document.body?.dataset.readerRetryBootstrap === 'ready';",
            requiring: binding
        ) as? Bool
        guard isBootstrap == true, !Task.isCancelled,
              caller.currentJavaScriptBindingToken == binding, realm == nil else { return }
        do {
            // Finish isolated MainActor fixture setup before rendering can suspend.
            let realm = try Realm(configuration: .init(
                inMemoryIdentifier: UUID().uuidString,
                objectTypes: [HistoryRecord.self]
            ), queue: nil)
            let row = HistoryRecord()
            row.url = url
            row.title = "Retry fixture"
            row.isReaderModeByDefault = true
            row.isReaderModeAvailable = false
            row.isReaderModeOfferHidden = false
            row.rssContainsFullContent = true
            row.updateCompoundKey()
            try realm.write { realm.add(row) }
            self.realm = realm
            reader.pageURL = url
            reader.content = row
            reader.isRenderingReaderHTML = true
            mode.showReaderView(readerContent: reader, scriptCaller: caller)
            await mode.waitForReaderModeRender(for: url)
            if attempts == 1 {
                report = mode.currentPreparationFailure() == nil ? "Missing expected failure" : "Failed attempt 1"
            }
            recordRecoveryIfReady()
        } catch {
            report = "Fixture setup failed: \(error)"
        }
    }

    func recordRecoveryIfReady() {
        guard attempts == 2,
              viewModel.state.hasReaderRenderReady,
              !mode.isReaderModeLoading,
              mode.currentPreparationFailure() == nil,
              navigator.debugLoadSnapshot.lastDataLoadBaseURL == url.absoluteString else { return }
        report = "Recovered after 2 attempts"
    }
}
#endif
