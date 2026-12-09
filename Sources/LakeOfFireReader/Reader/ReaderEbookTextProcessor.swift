import Foundation
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftSoup

private let ebookTextProcessorReplaceTextDetailedLoggingEnabled: Bool = {
#if DEBUG
    ProcessInfo.processInfo.environment["MANABI_REPLACETEXT_DETAILED_LOGS"] == "1"
#else
    false
#endif
}()

@inline(__always)
private func bodyHasDirectReaderSentinel(_ body: Element) -> Bool {
    for index in 0..<body.childNodeSize() {
        if let element = body.childNode(index) as? Element,
           element.tagName() == "reader-sentinel" {
            return true
        }
    }
    return false
}

internal extension URL {
    /// Backport of iOS 16+ `appending(queryItems:)` for iOS 15
    func appending(queryItems items: [URLQueryItem]) -> URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else {
            return self
        }
        var existingItems = components.queryItems ?? []
        existingItems.append(contentsOf: items)
        components.queryItems = existingItems
        return components.url ?? self
    }
}

internal func preprocessEbookContent(doc: SwiftSoup.Document) -> SwiftSoup.Document {
    // Apply visibility sentinels. In the ebook pipeline this must run after
    // reader tags are injected, so sentinels never split text before MeCab sees it.
    guard let body = doc.body() else { return doc }
    if bodyHasDirectReaderSentinel(body) {
        _ = try? body.getElementsByTag("reader-sentinel").remove()
    }
    do {
        let startSentinel = Element(Tag("reader-sentinel"), "")
        try startSentinel.attr("id", "reader-sentinel-0")
        _ = try? body.prependChild(startSentinel)

        let endSentinel = Element(Tag("reader-sentinel"), "")
        try endSentinel.attr("id", "reader-sentinel-1")
        _ = try? body.appendChild(endSentinel)
        return doc
    } catch {
        return doc
    }
}

public enum EbookHTMLProcessingContext {
    @TaskLocal public static var isEbookHTML: Bool = false
}

public struct EbookProcessingVariant: Hashable, Sendable {
    public let availableDictionaryIDs: [String]
    public let includeJLPTClasses: Bool
    public let romajiModeEnabled: Bool

    public init(
        availableDictionaryIDs: [String],
        includeJLPTClasses: Bool,
        romajiModeEnabled: Bool
    ) {
        self.availableDictionaryIDs = Array(Set(availableDictionaryIDs)).sorted()
        self.includeJLPTClasses = includeJLPTClasses
        self.romajiModeEnabled = romajiModeEnabled
    }

    public static let unspecified = EbookProcessingVariant(
        availableDictionaryIDs: [],
        includeJLPTClasses: false,
        romajiModeEnabled: false
    )
}

public enum EbookProcessingVariantContext {
    @TaskLocal public static var current: EbookProcessingVariant?
}

/// One existing document package and its original publication admission.
/// The lease owns immutable bytes; the admission also checks that this reader
/// still uses that lease, since another reader may legitimately retain it.
public struct EbookPackageProcessingSource: Sendable {
    public let lease: ReaderEBookServingLease
    private let admission: @MainActor @Sendable () throws -> Void

    public init(
        lease: ReaderEBookServingLease,
        admission: @escaping @MainActor @Sendable () throws -> Void
    ) {
        self.lease = lease
        self.admission = admission
    }

    @MainActor
    public func validate() throws {
        try Task.checkCancellation()
        try lease.validate()
        try admission()
        try lease.validate()
        try Task.checkCancellation()
    }
}

public enum EbookPackageProcessingContext {
    @TaskLocal public static var source: EbookPackageProcessingSource?
}

public typealias EbookProcessingVariantProvider = @Sendable () async -> EbookProcessingVariant

public func ebookTextProcessor(
    contentURL: URL,
    sectionLocation: String,
    content: String,
    contentFingerprint: String?,
    isCacheWarmer: Bool,
    processReadabilityContent: ((String, URL, URL?, Bool, Bool, String?, ((SwiftSoup.Document) async -> SwiftSoup.Document)) async throws -> SwiftSoup.Document)?,
    processHTMLDocument: EbookHTMLDocumentProcessor?,
    processHTMLBytes: (([UInt8], Bool) async -> [UInt8])?,
    processHTML: ((String, Bool) async -> String)?
) async throws -> EbookProcessedSectionPayload {
    var sectionLocationComponents = URLComponents(url: contentURL, resolvingAgainstBaseURL: false)
    var sectionLocationQueryItems = sectionLocationComponents?.queryItems ?? []
    sectionLocationQueryItems.removeAll { $0.name == "subpath" }
    sectionLocationQueryItems.append(URLQueryItem(name: "subpath", value: sectionLocation))
    sectionLocationComponents?.queryItems = sectionLocationQueryItems
    let sectionLocationURL = sectionLocationComponents?.url ?? contentURL
    
    do {
        try Task.checkCancellation()
        var doc: SwiftSoup.Document?
        
        if let processReadabilityContent {
            doc = try await processReadabilityContent(
                content,
                contentURL,
                sectionLocationURL,
                isCacheWarmer,
                true,
                contentFingerprint,
                { $0 }
            )
            try Task.checkCancellation()
        }
        
        if doc == nil {
            // TODO: Consolidate our parsing boilerplate
            let isXML = content.hasPrefix("<?xml") || content.hasPrefix("<?XML") // TODO: Case insensitive
            let parser = isXML ? SwiftSoup.Parser.xmlParser() : SwiftSoup.Parser.htmlParser()
            doc = try SwiftSoup.parse(content, sectionLocationURL.absoluteString, parser)
            doc?.outputSettings().prettyPrint(pretty: false).syntax(syntax: isXML ? .xml : .html)
            doc?.outputSettings().charset(.utf8)
            if isXML {
                doc?.outputSettings().escapeMode(.xhtml)
            }
        }
        
        guard var doc else {
            print("Error: Unexpectedly failed to receive doc")
            return EbookProcessedSectionPayload(
                documentHTML: Data(content.utf8),
                segmentSidecar: Data()
            )
        }
        
#if DEBUG
        let coldTrace = ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
        let tAfterReadability = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
        try processForReaderMode(
            doc: doc,
            url: sectionLocationURL, //nil,
            contentSectionLocationIdentifier: sectionLocation,
            isEBook: true,
            isCacheWarmer: isCacheWarmer,
            defaultTitle: nil,
            imageURL: nil,
            injectEntryImageIntoHeader: false,
            defaultFontSize: 20 // TODO: Pass this in from ReaderViewModel...
        )
        doc = preprocessEbookContent(doc: doc)
#if DEBUG
        let tAfterReaderMode = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
        
        var payload: EbookProcessedSectionPayload
        if let processHTMLDocument {
            guard let completionProof = EbookReaderProcessingCompletionProof(
                sourceDocument: doc
            ) else {
                return EbookProcessedSectionPayload(
                    documentHTML: Data(try doc.outerHtmlUTF8()),
                    segmentSidecar: Data()
                )
            }
#if DEBUG
            let tAfterProofInit = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
            let processedPayload: EbookProcessedSectionPayload = try await EbookHTMLProcessingContext.$isEbookHTML.withValue(true) {
                try await processHTMLDocument(doc, isCacheWarmer, completionProof)
            }
#if DEBUG
            if coldTrace {
                let tAfterDocProc = CFAbsoluteTimeGetCurrent()
                let ms = { (d: Double) in Int((d * 1000).rounded()) }
                print("[COLD-PERF] ebookTextProc.post section=\(sectionLocation) warmer=\(isCacheWarmer) readerMode=\(ms(tAfterReaderMode - tAfterReadability))ms proofInit=\(ms(tAfterProofInit - tAfterReaderMode))ms docProc=\(ms(tAfterDocProc - tAfterProofInit))ms")
            }
#endif
            try Task.checkCancellation()
            payload = processedPayload
        } else {
            var htmlBytes = try doc.outerHtmlUTF8()
            if let processHTMLBytes {
                guard let completionProof = EbookReaderProcessingCompletionProof(
                    sourceDocument: doc
                ) else {
                    return EbookProcessedSectionPayload(
                        documentHTML: Data(htmlBytes),
                        segmentSidecar: Data()
                    )
                }
                htmlBytes = await EbookHTMLProcessingContext.$isEbookHTML.withValue(true) {
                    await processHTMLBytes(
                        htmlBytes,
                        isCacheWarmer
                    )
                }
                try Task.checkCancellation()
                payload = splitCanonicalReaderSegmentSidecar(
                    from: htmlBytes,
                    completionProof: completionProof
                ) ?? EbookProcessedSectionPayload(
                    documentHTML: Data(htmlBytes),
                    segmentSidecar: Data()
                )
            } else {
                payload = splitCanonicalReaderSegmentSidecar(from: htmlBytes)
                    ?? EbookProcessedSectionPayload(
                        documentHTML: Data(htmlBytes),
                        segmentSidecar: Data()
                    )
            }
        }

        if let processHTML {
            let html = await EbookHTMLProcessingContext.$isEbookHTML.withValue(true) {
                await processHTML(
                    String(decoding: payload.documentHTML, as: UTF8.self),
                    isCacheWarmer
                )
            }
            try Task.checkCancellation()
            if !html.utf8.elementsEqual(payload.documentHTML) {
                let transformedDocumentHTML = Data(html.utf8)
                // A downstream transform has no morphology coverage proof for
                // text it may have introduced. Preserve the sidecar only as
                // nonauthoritative diagnostic data and require reprocessing.
                payload = EbookProcessedSectionPayload(
                    documentHTML: transformedDocumentHTML,
                    segmentSidecar: payload.segmentSidecar
                )
            }
        }

        try Task.checkCancellation()
        return payload
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        if Task.isCancelled {
            throw CancellationError()
        }
        if ebookTextProcessorReplaceTextDetailedLoggingEnabled {
            debugPrint("Error processing readability content for ebook", error)
        }
    }
    return EbookProcessedSectionPayload(
        documentHTML: Data(content.utf8),
        segmentSidecar: Data()
    )
}
