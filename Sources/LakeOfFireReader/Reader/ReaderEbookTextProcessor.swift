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
private func bodyStartsWithReaderSentinel(_ body: Element) -> Bool {
    for index in 0..<body.childNodeSize() {
        let node = body.childNode(index)
        if let textNode = node as? TextNode, textNode.isBlank() {
            continue
        }
        guard let element = node as? Element else {
            return false
        }
        return element.tagName() == "reader-sentinel"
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

private func normalizedEbookNetworkPath(_ authored: String) -> String? {
    let value = authored.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\u{000C}"))
    guard value.hasPrefix("//") else { return nil }
    let authorityAndPath = value.prefix { $0 != "?" && $0 != "#" }
    let authority = authorityAndPath.dropFirst(2).prefix { $0 != "/" }
    guard !authority.isEmpty, !authority.utf8.contains(0x20), !authorityAndPath.contains("\\"),
          !authorityAndPath.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }) else { return nil }
    let absolute = "https:" + value
    // Older Foundation versions need spaces escaped for validation. WebKit
    // still receives the authored path, query and fragment without reserialization.
    let validationURL = "https:" + value.replacingOccurrences(of: " ", with: "%20")
    guard let host = URL(string: validationURL)?.host, !host.isEmpty else { return nil }
    return absolute
}

private func ebookSrcsetASCIIWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0c || byte == 0x0d
}

private func normalizedEbookSrcset(_ value: String) -> String? {
    let input = value.utf8
    var cursor = input.startIndex
    var copiedThrough = cursor
    var output: [UInt8] = []

    // Find candidate URL tokens using the HTML srcset splitting/tokenizing rules.
    // Leave descriptor validation to WebKit and copy every byte outside replaced URLs.
    while cursor != input.endIndex {
        while cursor != input.endIndex,
              ebookSrcsetASCIIWhitespace(input[cursor]) || input[cursor] == 0x2c {
            input.formIndex(after: &cursor)
        }
        guard cursor != input.endIndex else { break }
        let urlStart = cursor
        while cursor != input.endIndex, !ebookSrcsetASCIIWhitespace(input[cursor]) {
            input.formIndex(after: &cursor)
        }
        var urlEnd = cursor
        while urlEnd != urlStart, input[input.index(before: urlEnd)] == 0x2c {
            input.formIndex(before: &urlEnd)
        }
        let url = input[urlStart..<urlEnd]
        if url.starts(with: [0x2f, 0x2f]),
           let normalized = normalizedEbookNetworkPath(String(decoding: url, as: UTF8.self)) {
            output.append(contentsOf: input[copiedThrough..<urlStart])
            output.append(contentsOf: normalized.utf8)
            copiedThrough = urlEnd
        }
        if urlEnd != cursor { continue }

        var inParentheses = false
        while cursor != input.endIndex {
            let byte = input[cursor]
            input.formIndex(after: &cursor)
            if inParentheses {
                if byte == 0x29 { inParentheses = false }
            } else if byte == 0x2c {
                break
            } else if byte == 0x28 {
                inParentheses = true
            }
        }
    }
    guard copiedThrough != input.startIndex else { return nil }
    output.append(contentsOf: input[copiedThrough..<input.endIndex])
    return String(decoding: output, as: UTF8.self)
}

private func ebookResourceIsInInertOrForeignContent(_ element: Element, body: Element) -> Bool {
    var ancestor = element.parent()
    while let current = ancestor, current !== body {
        let localName = current.tagName().split(separator: ":").last?.lowercased()
        if localName == "template" || localName == "svg" || localName == "math" { return true }
        ancestor = current.parent()
    }
    return false
}

private func normalizeEbookResourceAttribute(
    _ attribute: String, on element: Element, using normalize: (String) -> String?
) {
    guard let value = try? element.attr(attribute), let normalized = normalize(value) else { return }
    _ = try? element.attr(attribute, normalized)
}

private func ebookImageIsInInlineSVG(_ image: Element, body: Element) -> Bool {
    let svgNamespace = "http://www.w3.org/2000/svg"
    var ancestor: Element? = image
    var foundSVGRoot = false
    var declaredNamespace: String?
    while let current = ancestor {
        if current === body {
            // The direct response is HTML, which also recognizes an unprefixed
            // <svg> without an xmlns declaration.
            return foundSVGRoot && (declaredNamespace ?? svgNamespace) == svgNamespace
        }
        let name = current.tagName().lowercased()
        switch name {
        case "template", "foreignobject", "desc", "title", "math":
            return false
        default:
            break
        }
        if !foundSVGRoot {
            if declaredNamespace == nil, current.hasAttr("xmlns") {
                declaredNamespace = try? current.attr("xmlns")
            }
            foundSVGRoot = name == "svg"
        }
        ancestor = current.parent()
    }
    return false
}

private func normalizeEbookPassiveResourceURLs(in doc: SwiftSoup.Document) {
    guard let body = doc.body(), let elements = try? body.select(
        "img[src], img[srcset], audio[src], video[src], video[poster], " +
        "audio > source[src], video > source[src], audio > track[src], video > track[src], picture > source[srcset]"
    ) else { return }

    for element in elements where !ebookResourceIsInInertOrForeignContent(element, body: body) {
        switch element.tagName().lowercased() {
        case "img":
            normalizeEbookResourceAttribute("src", on: element, using: normalizedEbookNetworkPath)
            normalizeEbookResourceAttribute("srcset", on: element, using: normalizedEbookSrcset)
        case "video":
            normalizeEbookResourceAttribute("src", on: element, using: normalizedEbookNetworkPath)
            normalizeEbookResourceAttribute("poster", on: element, using: normalizedEbookNetworkPath)
        case "source" where element.parent()?.tagName().lowercased() == "picture":
            normalizeEbookResourceAttribute("srcset", on: element, using: normalizedEbookSrcset)
        default:
            normalizeEbookResourceAttribute("src", on: element, using: normalizedEbookNetworkPath)
        }
    }

    guard let images = try? body.getElementsByTag("image") else { return }
    for image in images where ebookImageIsInInlineSVG(image, body: body) {
        let attribute = image.hasAttr("href") ? "href" : "xlink:href"
        normalizeEbookResourceAttribute(attribute, on: image, using: normalizedEbookNetworkPath)
    }
}

internal func preprocessEbookContent(doc: SwiftSoup.Document) -> SwiftSoup.Document {
    // Apply visibility sentinels. In the ebook pipeline this must run after
    // reader tags are injected, so sentinels never split text before MeCab sees it.
    guard let body = doc.body() else { return doc }
    if bodyStartsWithReaderSentinel(body) {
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
                { document in
                    normalizeEbookPassiveResourceURLs(in: document)
                    return document
                }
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
            if let doc { normalizeEbookPassiveResourceURLs(in: doc) }
        }
        
        guard var doc else {
            print("Error: Unexpectedly failed to receive doc")
            return EbookProcessedSectionPayload(
                documentHTML: Data(content.utf8),
                segmentSidecar: Data()
            )
        }
        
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
            let processedPayload: EbookProcessedSectionPayload = try await EbookHTMLProcessingContext.$isEbookHTML.withValue(true) {
                try await processHTMLDocument(doc, isCacheWarmer, completionProof)
            }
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
