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


let readabilityViewportMetaContent = "width=device-width, user-scalable=no, minimum-scale=1.0, maximum-scale=1.0, initial-scale=1.0"
let readabilityBylinePrefixRegex = try! NSRegularExpression(pattern: "^(by|par)\\s+", options: [.caseInsensitive])
let readerContentPublicationDateFallbackFormatter: DateFormatter = {
    ReaderDateFormatter.makeAbsoluteFormatter(dateStyle: .short)
}()
let readabilityClassesToPreserve: [String] = [
    "caption",
    "emoji",
    "hidden",
    "invisible",
    "sr-only",
    "visually-hidden",
    "visuallyhidden",
    "wp-caption",
    "wp-caption-text",
    "wp-smiley",
]

enum SwiftReadabilityProcessingOutcome {
    case success(SwiftReadabilityProcessingResult)
    case unavailable
    case failed
}


private extension String {
    var debugTitleFragment: String {
        let normalized = replacingOccurrences(of: "\n", with: "\\n")
        if normalized.isEmpty {
            return "\"\""
        }
        return "\"\(normalized.truncate(120, trailing: "…"))\""
    }
}

private extension Optional where Wrapped == String {
    var debugTitleFragment: String {
        guard let value = self else { return "<nil>" }
        return value.debugTitleFragment
    }
}

struct SwiftReadabilityProcessingResult {
    let outputHTML: String
}

func normalizeReadabilityBodyOrder(_ doc: SwiftSoup.Document) {
    guard let body = doc.body(),
          let readerHeader = try? doc.getElementById("reader-header"),
          let readerContent = try? doc.getElementById("reader-content") else {
        return
    }

    var nodesToMove: [SwiftSoup.Element] = []
    for child in body.children().array() {
        if child === readerHeader {
            break
        }
        if child === readerContent {
            continue
        }
        nodesToMove.append(child)
    }

    for node in nodesToMove.reversed() {
        try? readerContent.prependChild(node)
    }
}

func hasReaderContentMedia(in doc: SwiftSoup.Document) -> Bool {
    guard let readerContent = try? doc.getElementById("reader-content") else {
        return false
    }
    let selector = [
        "[data-readability-carousel=\"true\"]",
        "[data-readability-carousel=true]",
        "img",
        "picture",
        "video",
        "figure",
    ].joined(separator: ",")
    return ((try? readerContent.select(selector).isEmpty()) == false)
}

enum ReadabilityHTMLEscapeBytes {
    static let ampersand = UInt8(ascii: "&")
    static let lessThan = UInt8(ascii: "<")
    static let greaterThan = UInt8(ascii: ">")
    static let quotationMark = UInt8(ascii: "\"")
    static let ampersandEntity = Array("&amp;".utf8)
    static let lessThanEntity = Array("&lt;".utf8)
    static let greaterThanEntity = Array("&gt;".utf8)
    static let quotationMarkEntity = Array("&quot;".utf8)
}

func escapeReadabilityUTF8(
    _ bytes: UnsafeBufferPointer<UInt8>,
    original: String
) -> String {
    guard let firstEscapeIndex = bytes.firstIndex(where: { byte in
        byte == ReadabilityHTMLEscapeBytes.ampersand
            || byte == ReadabilityHTMLEscapeBytes.lessThan
            || byte == ReadabilityHTMLEscapeBytes.greaterThan
            || byte == ReadabilityHTMLEscapeBytes.quotationMark
    }) else {
        return original
    }

    var escaped = [UInt8]()
    escaped.reserveCapacity(bytes.count + 16)
    escaped.append(contentsOf: bytes[..<firstEscapeIndex])
    for byte in bytes[firstEscapeIndex...] {
        switch byte {
        case ReadabilityHTMLEscapeBytes.ampersand:
            escaped.append(contentsOf: ReadabilityHTMLEscapeBytes.ampersandEntity)
        case ReadabilityHTMLEscapeBytes.lessThan:
            escaped.append(contentsOf: ReadabilityHTMLEscapeBytes.lessThanEntity)
        case ReadabilityHTMLEscapeBytes.greaterThan:
            escaped.append(contentsOf: ReadabilityHTMLEscapeBytes.greaterThanEntity)
        case ReadabilityHTMLEscapeBytes.quotationMark:
            escaped.append(contentsOf: ReadabilityHTMLEscapeBytes.quotationMarkEntity)
        default:
            escaped.append(byte)
        }
    }
    return String(decoding: escaped, as: UTF8.self)
}

func escapeReadabilityText(_ raw: String) -> String {
    if let escaped = raw.utf8.withContiguousStorageIfAvailable({ bytes in
        escapeReadabilityUTF8(bytes, original: raw)
    }) {
        return escaped
    }
    let bytes = Array(raw.utf8)
    return bytes.withUnsafeBufferPointer { buffer in
        escapeReadabilityUTF8(buffer, original: raw)
    }
}

func escapeReadabilityHTMLAttribute(_ raw: String) -> String {
    escapeReadabilityText(raw)
}

func normalizeReadabilityBylineText(_ rawByline: String) -> String {
    let trimmed = rawByline.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let nsByline = trimmed as NSString
    let range = NSRange(location: 0, length: nsByline.length)
    let stripped = readabilityBylinePrefixRegex.stringByReplacingMatches(
        in: trimmed,
        options: [],
        range: range,
        withTemplate: ""
    )
    let cleaned = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? trimmed : cleaned
}

func isInternalReaderURL(_ url: URL) -> Bool {
    url.scheme == "internal" && url.host == "local"
}

struct ReaderContentPublicationDateSnapshot: Sendable {
    let publicationDate: Date
    let displayAbsolutePublicationDate: Bool
    let contentType: String
}

struct ReaderContentRenderSnapshot: Equatable, Sendable {
    let url: URL
    let title: String
    let isTitlePrefixOfContent: Bool

    @MainActor init(content: any ReaderContentProtocol) {
        url = content.url
        title = content.title
        isTitlePrefixOfContent = content.isTitlePrefixOfContent
    }
}

func formattedReaderContentPublicationDate(_ snapshot: ReaderContentPublicationDateSnapshot) -> String {
    if snapshot.displayAbsolutePublicationDate {
        return ReaderDateFormatter.absoluteString(from: snapshot.publicationDate, dateFormatter: readerContentPublicationDateFallbackFormatter)
    }
    return ReaderDateFormatter.relativeString(from: snapshot.publicationDate)
        ?? ReaderDateFormatter.absoluteString(from: snapshot.publicationDate, dateFormatter: readerContentPublicationDateFallbackFormatter)
}

internal func readerContentPublicationDateFallback(for url: URL) async -> String? {
    let resolvedURL = ReaderContentLoader.getContentURL(fromLoaderURL: url) ?? url
    let snapshot = try? await { @RealmBackgroundActor () -> ReaderContentPublicationDateSnapshot? in
        let matches = try await ReaderContentLoader.loadAll(url: resolvedURL)
        let candidates = matches.compactMap { content -> ReaderContentPublicationDateSnapshot? in
            guard content.displayPublicationDate || content.isPhysicalMedia,
                  let publicationDate = content.publicationDate else {
                return nil
            }
            return ReaderContentPublicationDateSnapshot(
                publicationDate: publicationDate,
                displayAbsolutePublicationDate: content.displayAbsolutePublicationDate,
                contentType: String(describing: type(of: content))
            )
        }
        return candidates.first { $0.contentType != String(describing: HistoryRecord.self) } ?? candidates.first
    }()

    guard let snapshot else {
        return nil
    }

    let fallback = formattedReaderContentPublicationDate(snapshot)
    return fallback
}

@MainActor
internal func readerContentPublicationDateFallback(
    for content: any ReaderContentProtocol,
    renderGeneration: UUID? = nil,
    loadURLFallback: @MainActor (URL) async -> String? = {
        await readerContentPublicationDateFallback(for: $0)
    }
) async -> String? {
    // Full-content RSS records carry the date and display preference for
    // their saved body. A missing or disabled date also resolves locally.
    let usesSavedFeedMetadata = content.rssContainsFullContent
    if !(content is HistoryRecord) || usesSavedFeedMetadata,
       (content.displayPublicationDate || content.isPhysicalMedia),
       let publicationDate = content.publicationDate {
        ReaderArticleRenderTrace.record(
            "Reader Publication Date From Record", url: content.url, generation: renderGeneration
        )
        return formattedReaderContentPublicationDate(
            ReaderContentPublicationDateSnapshot(
                publicationDate: publicationDate,
                displayAbsolutePublicationDate: content.displayAbsolutePublicationDate,
                contentType: String(describing: type(of: content))
            )
        )
    }
    if usesSavedFeedMetadata {
        ReaderArticleRenderTrace.record(
            "Reader Publication Date Unavailable In Record", url: content.url, generation: renderGeneration
        )
        return nil
    }
    ReaderArticleRenderTrace.record(
        "Reader Publication Date Related Lookup Start", url: content.url, generation: renderGeneration
    )
    return await loadURLFallback(content.url)
}

let readerTitleTrackingSectionStart = #"<div class="mnb-tracking-section mnb-tracking-section-title" data-mnb-tracking-section-kind="title" data-mnb-tracking-section-read="true">"#

internal func buildCanonicalReadabilityHTML(
    title: String,
    byline: String,
    publishedTime: String?,
    content: String,
    contentURL: URL,
    hideReaderTitle: Bool = false
) -> String {
    let resolvedTitle = escapeReadabilityText(title)
    let resolvedByline = escapeReadabilityText(normalizeReadabilityBylineText(byline))
    let readerFontSize = UserDefaults.standard.object(forKey: "readerFontSize") as? Double
    let viewOriginal = isInternalReaderURL(contentURL) ? nil : "<a class=\"reader-view-original\" href=\"\(escapeReadabilityHTMLAttribute(contentURL.absoluteString))\">View Original</a>"
    let bylineLine = resolvedByline.isEmpty
        ? ""
        : "<div id=\"reader-byline-line\" class=\"byline-line\"><span class=\"byline-label\">By</span> <span id=\"reader-byline\" class=\"byline\">\(resolvedByline)</span></div>"
    let publicationDateItem = publishedTime.map { publishedTime in
        let text = escapeReadabilityText(publishedTime)
        let accessibilityLabel = escapeReadabilityHTMLAttribute(
            "Reader metadata date: \(publishedTime)"
        )
        return "<span id=\"reader-publication-date\" aria-label=\"\(accessibilityLabel)\">\(text)</span>"
    }
    let metaItems = [
        publicationDateItem,
        viewOriginal,
    ]
        .compactMap { $0 }
    let metaLine = metaItems.isEmpty
        ? ""
        : """
        <div id="reader-meta-line" class="byline-meta-line">\(metaItems.joined(separator: "<span class=\"reader-meta-divider\">·</span>"))</div>
        """
    let actionLine = """
        <div id="reader-header-actions"></div>
        """
    let availabilityAttributes = "data-mnb-reader-mode-available=\"true\" data-mnb-reader-mode-available-for=\"\(escapeReadabilityHTMLAttribute(contentURL.absoluteString))\" data-mnb-reader-render-ready=\"1\""
    let suppressionBodyClass = ReaderContentLoader.snippetReaderTitleSuppressionBodyClass
    let bodyStyle = readerAdaptiveMaxWidthStyleDeclaration(readerFontSize: readerFontSize)
    let titleSuppressionCSS = """
    body.\(suppressionBodyClass) #reader-title {
        display: none !important;
    }
    """
    let bodyClass = hideReaderTitle
        ? "readability-mode \(suppressionBodyClass)"
        : "readability-mode"
    return """
    <!DOCTYPE html>
    <html>
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="\(readabilityViewportMetaContent)">
            <style type="text/css" id="swiftuiwebview-readability-styles">\(readerModeReadabilityCSS)
            \(titleSuppressionCSS)</style>
            <title>\(resolvedTitle)</title>
        </head>
        <body class="\(bodyClass)" style="\(escapeReadabilityHTMLAttribute(bodyStyle))" \(availabilityAttributes)>
            <div id="reader-header" class="header">
                \(readerTitleTrackingSectionStart)
                    <h1 id="reader-title">\(resolvedTitle)</h1>
                </div>
                <div id="reader-byline-container">
                    \(bylineLine)
                    \(metaLine)
                </div>
                \(actionLine)
            </div>
            <div id="reader-content">
                \(content)
            </div>
            <script>
                \(Readability.shared.scripts)
            </script>
        </body>
    </html>
    """
}

internal func bodyInnerHTML(from html: String) -> String? {
    guard let doc = try? SwiftSoup.parse(html) else {
        return nil
    }
    return try? doc.body()?.html()
}

internal func hasReadabilityModeBodyClassMarkup(in html: String) -> Bool {
    html.range(of: #"<body[^>]*class=['"][^'"]*\breadability-mode\b[^'"]*['"]"#, options: .regularExpression) != nil
}

internal func hasReaderContentNodeMarkup(in html: String) -> Bool {
    html.range(of: #"<[^>]+id=['"]reader-content['"]"#, options: .regularExpression) != nil
}

internal func hasCanonicalReadabilityMarkup(in html: String) -> Bool {
    hasReadabilityModeBodyClassMarkup(in: html) && hasReaderContentNodeMarkup(in: html)
}

internal func hasPersistedReaderSegmentMarkup(in html: String) -> Bool {
    guard hasCanonicalReadabilityMarkup(in: html) else { return false }
    // Persisted scripts may have been stripped or externalized. Native-owned
    // wrappers still require re-admission or clean regeneration in both cases.
    return html.range(
        of: #"<m-(?:m|s|c|t)(?:\s|>)"#,
        options: [.regularExpression, .caseInsensitive]
    ) != nil
}

/// Removes only markup that the native reader processor owns from a persisted
/// snippet so it can be submitted to the current readability processor again.
/// Source ruby is left intact unless the native ruby marker identifies it as
/// generated. The reader tags are structural wrappers, so unwrapping them
/// preserves text and the order of adjacent source nodes.
internal func recoverPersistedSnippetSourceHTMLForProcessing(_ html: String) -> String? {
    guard let document = try? SwiftSoup.parse(html),
          (try? document.getElementById("reader-content")) != nil else {
        return nil
    }
    document.outputSettings().prettyPrint(pretty: false).syntax(syntax: .html)
    document.outputSettings().charset(.utf8)

    let generatedSidecarSelectors = [
        "script#mnb-segment-metadata",
        "script#mnb-segment-metadata-aggregate",
        "meta[name=mnb-segment-sidecar]",
        "[data-mnb-seg-meta]",
        "[data-mnb-seg-meta-aggregate]",
        "[data-mnb-title-seg-meta]",
    ]
    for selector in generatedSidecarSelectors {
        try? document.select(selector).remove()
    }

    for ruby in (try? document.getElementsByTag("ruby").array()) ?? [] {
        let isGenerated = (try? ruby.hasClass("mnb-gen")) == true
            || (try? ruby.attr("data-mnb-generated")) == "true"
        guard isGenerated else { continue }
        try? ruby.select("rt, rp").remove()
        try? ruby.unwrap()
    }

    for selector in ["m-m", "m-t", "m-s", "m-c"] {
        try? document.select(selector).unwrap()
    }

    let generatedAttributes = [
        "data-mnb-cache-reset-epoch",
        "data-mnb-cache-reset-generation",
        "data-mnb-analysis-session-cache-identifier",
        "data-mnb-native-sidecar-content-fingerprint",
        "data-mnb-initial-source-reading-memory",
        "data-mnb-source-reading-memory-changed",
        "data-mnb-native-dictionaries-key",
        "data-mnb-native-processor-schema",
        "data-mnb-has-reader-segments",
        "data-mnb-seg-meta-token",
        "data-mnb-reader-render-ready",
        "data-mnb-reader-render-generation",
        "data-mnb-reader-mode-available",
        "data-mnb-reader-mode-available-for",
    ]
    for element in (try? document.select("html, body, [data-mnb-seg-meta-token]").array()) ?? [] {
        for attribute in generatedAttributes {
            try? element.removeAttr(attribute)
        }
    }

    guard let body = document.body(),
          let content = try? body.getElementById("reader-content"),
          let contentHTML = try? content.html(),
          !contentHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
    }
    return try? document.outerHtml()
}

internal func processPersistedSnippetWithCurrentReadabilityProcessor(
    document: SwiftSoup.Document,
    readabilityContent: String,
    url: URL,
    tracksReadingProgress: Bool,
    processReadabilityContent: EbookReadabilityContentProcessor?,
    republishReaderModeRuntimeAuthority: ((SwiftSoup.Document, URL, URL?) async -> Bool)?,
    preprocessDoc: @escaping EbookDocumentTransform
) async throws -> SwiftSoup.Document {
    if let republishReaderModeRuntimeAuthority,
       await republishReaderModeRuntimeAuthority(document, url, nil) {
        return document
    }

    guard let processReadabilityContent,
          let sourceHTML = recoverPersistedSnippetSourceHTMLForProcessing(readabilityContent) else {
        throw ReaderModeRuntimeAuthorityError.unavailable
    }
    return try await processReadabilityContent(
        sourceHTML,
        url,
        nil,
        false,
        tracksReadingProgress,
        nil,
        preprocessDoc
    )
}

internal struct ReaderSnippetFinalDocumentSnapshot: Equatable, Sendable {
    let parsedSuccessfully: Bool
    let readerContentContainerPresent: Bool
    let segmentCount: Int
    let inlineSidecarPresent: Bool
    let externalSidecarDescriptorPresent: Bool
    let renderReadyMarkerPresent: Bool
    let renderGenerationPresent: Bool
    let fontPending: Bool
    let readerTextPresent: Bool

    static func make(htmlBytes: [UInt8]) -> ReaderSnippetFinalDocumentSnapshot {
        guard let html = String(bytes: htmlBytes, encoding: .utf8),
              let document = try? SwiftSoup.parse(html) else {
            return ReaderSnippetFinalDocumentSnapshot(
                parsedSuccessfully: false,
                readerContentContainerPresent: false,
                segmentCount: 0,
                inlineSidecarPresent: false,
                externalSidecarDescriptorPresent: false,
                renderReadyMarkerPresent: false,
                renderGenerationPresent: false,
                fontPending: false,
                readerTextPresent: false
            )
        }
        let root = try? document.getElementsByTag("html").first()
        // Match the user script's root-before-body nullish fallback. An invalid
        // root value must not be masked by an older valid body generation.
        let generationText = (try? root?.hasAttr("data-mnb-reader-render-generation")) == true
            ? (try? root?.attr("data-mnb-reader-render-generation"))
            : (try? document.body()?.attr("data-mnb-reader-render-generation"))
        return ReaderSnippetFinalDocumentSnapshot(
            parsedSuccessfully: true,
            readerContentContainerPresent: (try? document.getElementById("reader-content")) != nil,
            segmentCount: (try? document.select("m-m").count) ?? 0,
            inlineSidecarPresent: (try? document.getElementById("mnb-segment-metadata")) != nil,
            externalSidecarDescriptorPresent: !((try? document.select(
                "meta[name=mnb-segment-sidecar]"
            ).array()) ?? []).isEmpty,
            renderReadyMarkerPresent: (try? document.select(
                "html[data-mnb-reader-render-ready=1], body[data-mnb-reader-render-ready=1]"
            ).isEmpty()) == false,
            renderGenerationPresent: generationText.flatMap(UUID.init(uuidString:)) != nil,
            fontPending: (try? root?.attr("data-mnb-font-pending")) == "1",
            readerTextPresent: !((try? document.getElementById("reader-content")?.text()) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }
}

internal enum ReaderArticleRenderTrace {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "io.manabi.reader",
        category: .pointsOfInterest
    )

    private static let logsToConsole = ProcessInfo.processInfo.arguments.contains("--reader-load-trace")

    static var isEnabled: Bool { log.signpostsEnabled || logsToConsole }

    static func record(_ phase: StaticString, url: URL, generation: UUID? = nil) {
        guard isEnabled else { return }
        let contentURL = url.canonicalReaderContentURLForHotfix()
        guard contentURL.scheme == "http" || contentURL.scheme == "https" else { return }
        let generationID = generation?.uuidString ?? "-"
        os_signpost(.event, log: log, name: phase, "generation=%{public}@", generationID)
        if logsToConsole {
            let time = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
            let line = "ReaderLoadTrace t=\(time) phase=\(phase) generation=\(generationID)\n"
            try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
        }
    }
}

@MainActor
func readerModeMetadataFlagsRequireWrite(for content: any ReaderContentProtocol) -> Bool {
    // FeedEntry exposes these three flags as derived values with ignored
    // setters. Treating them as pending changes only causes an empty Realm
    // transaction and an unnecessary change-metadata refresh.
    guard !(content is FeedEntry) else { return false }
    return content.isReaderModeByDefault == false
        || content.isReaderModeAvailable == true
        || content.isReaderModeOfferHidden == true
}

internal enum ReaderSnippetFinalDocumentDiagnostics {
    static let logPrefix = "ReaderSnippetProcessingDiagnostics"

    /// Call only at finite native phases or document lifecycle events, never
    /// for the DOM observer/poll stream. No clipboard or document text is logged.
    static func record(_ phase: String, contentURL: URL, generation: UUID? = nil) {
#if DEBUG
        guard contentURL.canonicalReaderContentURLForHotfix().isSnippetURL,
              ProcessInfo.processInfo.arguments.contains("--ui-test-enable-presentation-routing-diagnostics")
                || ProcessInfo.processInfo.arguments.contains("--ui-test-enable-snippet-processing-diagnostics")
                || ProcessInfo.processInfo.arguments.contains("--ui-test-enable-lookup-probe") else { return }
        NSLog("ReaderSnippetProcessingDiagnostics phase=%@ generation=%@ cancelled=%@",
              phase, generation?.uuidString ?? "nil", String(Task.isCancelled))
#endif
    }

    static func emitIfEnabled(htmlBytes: [UInt8], contentURL: URL) {
#if DEBUG
        guard contentURL.isSnippetURL,
              ProcessInfo.processInfo.arguments.contains("--ui-test-enable-lookup-probe")
                || ProcessInfo.processInfo.arguments.contains("--ui-test-enable-presentation-routing-diagnostics")
                || ProcessInfo.processInfo.arguments.contains("--ui-test-enable-snippet-processing-diagnostics") else {
            return
        }
        let snapshot = ReaderSnippetFinalDocumentSnapshot.make(htmlBytes: htmlBytes)
        NSLog("%@",
            "\(logPrefix) stage=finalDocument isSnippet=true contentURL=\(contentURL.absoluteString) "
                + "parsedSuccessfully=\(snapshot.parsedSuccessfully) "
                + "readerContentContainerPresent=\(snapshot.readerContentContainerPresent) "
                + "segmentCount=\(snapshot.segmentCount) "
                + "inlineSidecarPresent=\(snapshot.inlineSidecarPresent) "
                + "externalSidecarDescriptorPresent=\(snapshot.externalSidecarDescriptorPresent) "
                + "renderReadyMarkerPresent=\(snapshot.renderReadyMarkerPresent) "
                + "renderGenerationPresent=\(snapshot.renderGenerationPresent) "
                + "fontPending=\(snapshot.fontPending) readerTextPresent=\(snapshot.readerTextPresent)"
        )
#endif
    }
}

func stripRuntimeReadabilityAssets(from html: String) -> String {
    guard hasCanonicalReadabilityMarkup(in: html),
          let doc = try? SwiftSoup.parse(html) else {
        return html
    }

    try? doc.select("script").remove()
    try? doc.select([
        "style#swiftuiwebview-readability-styles",
        "style#mnb-mark-read-buttons-visibility-style",
        "style#mnb-readability-styles",
    ].joined(separator: ",")).remove()
    return (try? doc.outerHtml()) ?? html
}

func readabilitySubstringCount(_ needle: String, in haystack: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    var count = 0
    var searchRange = haystack.startIndex..<haystack.endIndex
    while let range = haystack.range(of: needle, options: [.caseInsensitive], range: searchRange) {
        count += 1
        searchRange = range.upperBound..<haystack.endIndex
    }
    return count
}

func looksLikeStaleCachedCanonicalReadabilityHTML(_ html: String, url: URL) -> Bool {
    guard hasCanonicalReadabilityMarkup(in: html),
          let host = url.host?.lowercased(),
          host == "hypebeast.com" || host.hasSuffix(".hypebeast.com") else {
        return false
    }
    return readabilitySubstringCount("data-readability-carousel", in: html) == 0
}

internal func markReaderRenderReady(
    in doc: SwiftSoup.Document,
    renderGeneration: UUID? = nil
) {
    try? doc.select("html").first()?.attr("data-mnb-reader-render-ready", "1")
    try? doc.body()?.attr("data-mnb-reader-render-ready", "1")
    if let renderGeneration {
        let value = renderGeneration.uuidString
        try? doc.select("html").first()?.attr("data-mnb-reader-render-generation", value)
        try? doc.body()?.attr("data-mnb-reader-render-generation", value)
    }
}

internal func markReaderSubscriptionInactiveByDefault(in doc: SwiftSoup.Document) {
    guard let body = doc.body(),
          ((try? body.hasAttr("data-mnb-subscription-is-active")) ?? false) == false else {
        return
    }
    try? body.attr("data-mnb-subscription-is-active", "false")
}

internal func titleFromReadabilityHTML(_ html: String) -> String? {
    if let doc = try? SwiftSoup.parse(html),
       let title = titleFromReadabilityDocument(doc) {
        return title
    }

    func normalisedTitle(_ raw: String?) -> String? {
        let trimmed = (raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.truncate(36)
    }

    let stripped = html.strippingHTML().trimmingCharacters(in: .whitespacesAndNewlines)
    guard !stripped.isEmpty else { return nil }
    let candidate = stripped.components(separatedBy: "\n").first ?? stripped
    return normalisedTitle(candidate)
}

func readerHeadingTextWithoutRuby(_ heading: SwiftSoup.Element?) -> String? {
    guard let copy = heading?.copy() as? SwiftSoup.Element else { return nil }
    // Annotations belong to the rendered heading, not its saved plain title.
    try? copy.select("rt, rp, rtc").remove()
    return try? copy.text()
}

/// Keep prepared lookup identities and ruby when a snippet's saved title is
/// unchanged. Replacing its children here would make JavaScript process the
/// same title again after native preparation and sidecar publication.
@discardableResult
internal func updateSnippetReaderTitleIfNeeded(
    in document: SwiftSoup.Document,
    title: String
) throws -> Bool {
    guard let heading = try document.getElementById("reader-title"),
          readerHeadingTextWithoutRuby(heading) != title else { return false }
    try heading.text(title)
    return true
}

func normalisedReadabilityTitle(_ raw: String?) -> String? {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed.truncate(36)
}

struct ReaderArticleTitleEvidence: Sendable {
    let heading: String
    let legacyFlattenedTitle: String?

    func replacement(for storedTitle: String) -> String? {
        if storedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || storedTitle == legacyFlattenedTitle {
            return heading
        }
        return nil
    }
}

func legacyFlattenedReadabilityTitle(
    in element: SwiftSoup.Element?, differingFrom heading: String
) -> String? {
    guard let element,
          let flattened = normalisedReadabilityTitle(try? element.text()),
          flattened != heading,
          (try? element.select("ruby rt, ruby rtc").first()) != nil else { return nil }
    return flattened
}

func readerArticleTitleEvidence(from html: String) -> ReaderArticleTitleEvidence? {
    guard let doc = try? SwiftSoup.parse(html) else { return nil }
    let headings = [try? doc.getElementById("reader-title"), try? doc.getElementsByTag("h1").first()]
    for case let element? in headings {
        guard let heading = normalisedReadabilityTitle(readerHeadingTextWithoutRuby(element)) else { continue }
        return ReaderArticleTitleEvidence(
            heading: heading, legacyFlattenedTitle: legacyFlattenedReadabilityTitle(in: element, differingFrom: heading)
        )
    }
    return nil
}

internal func titleFromReadabilityDocument(_ doc: SwiftSoup.Document) -> String? {
    if let readerTitleText = readerHeadingTextWithoutRuby(try? doc.getElementById("reader-title")),
       let title = normalisedReadabilityTitle(readerTitleText) {
        return title
    }

    if let headingText = readerHeadingTextWithoutRuby(try? doc.getElementsByTag("h1").first()),
       let title = normalisedReadabilityTitle(headingText) {
        return title
    }

    if let headTitle = try? doc.title(),
       let title = normalisedReadabilityTitle(headTitle) {
        return title
    }

    if let body = doc.body(),
       let bodyText = bodyTextExcludingReaderContent(from: body),
       let title = normalisedReadabilityTitle(bodyText) {
        return title
    }
    return nil
}

func bodyTextExcludingReaderContent(from body: SwiftSoup.Element) -> String? {
    let children = body.children().array()
    guard !children.isEmpty else {
        return try? body.text()
    }

    var candidates: [String] = []
    candidates.reserveCapacity(children.count)
    for child in children {
        if (try? child.attr("id")) == "reader-content" { continue }
        if (try? child.getElementById("reader-content")) != nil { continue }
        let text = (try? child.text())?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let text, !text.isEmpty {
            candidates.append(text)
        }
    }
    if candidates.isEmpty {
        return try? body.text()
    }
    return candidates.joined(separator: " ")
}

func canHaveReadabilityContent(for url: URL) -> Bool {
    if url.absoluteString == "about:blank" || url.isEBookURL {
        return false
    }
    return url.scheme?.lowercased() != "about"
}

func ensureReadabilityBodyExists(_ html: String) -> String {
    if html.range(of: "<body", options: .caseInsensitive) != nil {
        return html
    }
    return """
    <html>
    <head></head>
    <body>
    \(html)
    </body>
    </html>
    """
}

func stripTemplateTagsForReadability(_ html: String) -> String {
    guard html.range(of: "<template", options: .caseInsensitive) != nil else {
        return html
    }
    return html.replacingOccurrences(
        of: #"(?is)<template\b[^>]*>.*?</template>"#,
        with: "",
        options: .regularExpression
    )
}

func trimmedNonEmptyReadabilityText(_ raw: String?) -> String? {
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

internal func storedReaderDisplayTitleFallback(
    for content: any ReaderContentProtocol
) -> String? {
    trimmedNonEmptyReadabilityText(content.title)
}

internal func rebuildCanonicalStoredReadabilityHTML(
    html: String,
    contentURL: URL,
    content: any ReaderContentProtocol
) -> String? {
    rebuildCanonicalSnippetReadabilityHTML(
        html: html,
        contentURL: contentURL,
        fallbackTitle: storedReaderDisplayTitleFallback(for: content)
    )
}

func buildSnippetCanonicalReadabilityHTML(
    html: String,
    contentURL: URL,
    fallbackTitle: String?,
    publishedTime: String? = nil,
    preferredTitle: String? = nil,
    hideReaderTitleOverride: Bool? = nil
) -> String? {
    let normalizedHTML = ensureReadabilityBodyExists(html)
    if hasCanonicalReadabilityMarkup(in: normalizedHTML) {
        return rebuildCanonicalSnippetReadabilityHTML(
            html: normalizedHTML,
            contentURL: contentURL,
            fallbackTitle: fallbackTitle,
            publishedTime: publishedTime,
            preferredTitle: preferredTitle,
            hideReaderTitleOverride: hideReaderTitleOverride
        )
    }
    guard let rawContent = bodyInnerHTML(from: normalizedHTML)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawContent.isEmpty else {
        return nil
    }
    let resolvedTitle = trimmedNonEmptyReadabilityText(preferredTitle)
        ?? trimmedNonEmptyReadabilityText(fallbackTitle)
        ?? ""
    let sanitizedTitle = sanitizeReadabilityFragment(resolvedTitle)
    let sanitizedContent = sanitizeReadabilityFragment(rawContent)
    let shouldHideReaderTitle = hideReaderTitleOverride
        ?? ReaderContentLoader.snippetTitleMatchesGeneratedPrefix(
            resolvedTitle,
            sourceHTML: normalizedHTML
        )
    guard !sanitizedContent.isEmpty else {
        return nil
    }
    return buildCanonicalReadabilityHTML(
        title: sanitizedTitle,
        byline: "",
        publishedTime: publishedTime,
        content: sanitizedContent,
        contentURL: contentURL.canonicalReaderContentURLForHotfix(),
        hideReaderTitle: shouldHideReaderTitle
    )
}

func rebuildCanonicalSnippetReadabilityHTML(
    html: String,
    contentURL: URL,
    fallbackTitle: String?,
    publishedTime: String? = nil,
    preferredTitle: String? = nil,
    hideReaderTitleOverride: Bool? = nil
) -> String? {
    guard let document = try? SwiftSoup.parse(html) else {
        return nil
    }
    let titleElement = try? document.getElementById("reader-title")
    let extractedTitle = trimmedNonEmptyReadabilityText(readerHeadingTextWithoutRuby(titleElement))
    let extractedByline = (try? document.getElementById("reader-byline")?.text(trimAndNormaliseWhitespace: false))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let extractedPublicationDate = (try? document.getElementById("reader-publication-date")?.text(trimAndNormaliseWhitespace: false))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let extractedContent = (try? document.getElementById("reader-content")?.html())
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let extractedContent, !extractedContent.isEmpty else {
        return nil
    }

    // A generated list title can be truncated or contain legacy ruby readings.
    // Rebuild either from the full heading while preserving a distinct saved title.
    let savedTitle = trimmedNonEmptyReadabilityText(fallbackTitle)
    let savedDisplayTitle: String?
    if let savedTitle, let heading = normalisedReadabilityTitle(extractedTitle),
       savedTitle == heading || savedTitle == legacyFlattenedReadabilityTitle(in: titleElement, differingFrom: heading) {
        savedDisplayTitle = extractedTitle
    } else {
        savedDisplayTitle = savedTitle
    }
    let resolvedTitle = trimmedNonEmptyReadabilityText(preferredTitle)
        ?? savedDisplayTitle
        ?? extractedTitle
        ?? {
            let alternateHeadingTitle = (try? document.getElementsByTag("h1"))?.lazy
                .filter { $0 !== titleElement }
                .compactMap { trimmedNonEmptyReadabilityText(readerHeadingTextWithoutRuby($0)) }
                .first
            return alternateHeadingTitle ?? trimmedNonEmptyReadabilityText(try? document.title())
        }()
        ?? ""
    let sanitizedTitle = sanitizeReadabilityFragment(resolvedTitle)
    let sanitizedByline = sanitizeReadabilityFragment(extractedByline ?? "")
    let resolvedPublishedTime = trimmedNonEmptyReadabilityText(publishedTime)
        ?? trimmedNonEmptyReadabilityText(extractedPublicationDate)
    let sanitizedContent = sanitizeReadabilityFragment(extractedContent)
    let shouldHideReaderTitle = hideReaderTitleOverride
        ?? ReaderContentLoader.snippetTitleMatchesGeneratedPrefix(
            resolvedTitle,
            sourceHTML: extractedContent
        )
    guard !sanitizedContent.isEmpty else {
        return nil
    }

    return buildCanonicalReadabilityHTML(
        title: sanitizedTitle,
        byline: sanitizedByline,
        publishedTime: resolvedPublishedTime,
        content: sanitizedContent,
        contentURL: contentURL.canonicalReaderContentURLForHotfix(),
        hideReaderTitle: shouldHideReaderTitle
    )
}

@MainActor
func locallyRetrievableReaderHTML(
    for content: any ReaderContentProtocol,
    readerFileManager: ReaderFileManager,
    loadHTML: (@MainActor (any ReaderContentProtocol) async throws -> String?)? = nil
) async throws -> String? {
    guard !Task.isCancelled, !content.isInvalidated else { throw CancellationError() }
    let contentURL = content.url
    var html: String?
    if let loadHTML {
        html = try await loadHTML(content)
    } else {
        html = try await content.htmlToDisplay(readerFileManager: readerFileManager)
    }
    // The getter may intentionally return nil after physical invalidation.
    // Revalidate before even testing the retained managed row's URL/fallback.
    guard !Task.isCancelled, !content.isInvalidated, content.url == contentURL else {
        throw CancellationError()
    }
    if html == nil, contentURL.isSnippetURL {
        html = content.html
    }
    guard let html else {
        return nil
    }
    let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
    let result = trimmed.isEmpty ? nil : trimmed
    return result
}

func propagateReaderModeDefaults(
    for url: URL,
    primaryKey: String,
    primaryClassName: String,
    readabilityHTML: String,
    fallbackTitle: String?,
    derivedTitle: String? = nil,
    originalTitle: String,
    repairsArticleTitle: Bool,
    permitsCommit: @escaping @Sendable () -> Bool
) async throws {
    guard !url.isSnippetURL, permitsCommit(), !Task.isCancelled else { return }
    let titleWasBlank = originalTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let sourceTitle = repairsArticleTitle && (titleWasBlank
        || readabilityHTML.range(of: "<ruby", options: .caseInsensitive) != nil)
        ? readerArticleTitleEvidence(from: readabilityHTML) : nil
    let storageReadabilityHTML = stripRuntimeReadabilityAssets(from: readabilityHTML)
    let resolvedTitle = sourceTitle?.heading ?? derivedTitle ?? titleFromReadabilityHTML(storageReadabilityHTML) ?? fallbackTitle
    let primaryReplacement: String?
    if repairsArticleTitle, titleWasBlank {
        primaryReplacement = sourceTitle?.heading ?? titleFromReadabilityHTML(storageReadabilityHTML)
    } else {
        primaryReplacement = sourceTitle?.replacement(for: originalTitle)
    }
    try await ReaderContentLoader.propagateReaderModeDefaults(
        for: url,
        excludingPrimaryKey: primaryKey,
        primaryClassName: primaryClassName,
        readabilityHTML: storageReadabilityHTML,
        resolvedTitle: resolvedTitle,
        legacyFlattenedTitle: sourceTitle?.legacyFlattenedTitle,
        primaryTitleUpdate: primaryReplacement.map { (expected: originalTitle, replacement: $0) },
        account: ReaderModeProcessingAccountContext.account.map { ($0.access, $0.snapshot) },
        permitsCommit: permitsCommit
    )
}

// Shared DOM operations used by the native prepared dispatcher and the
// default page-world replacement. Page-world initialization stays separate.
let readerModeFrameContentReplacementDOMScript = """
var root = document.body
if (renderToSelector) {
    root = document.querySelector(renderToSelector)
}
if (typeof requireReplacementRoot !== 'undefined'
    && requireReplacementRoot && !root) { return false; }
var serialized = html

let xmlns = document.body?.getAttribute('xmlns')
if (xmlns) {
    let parser = new DOMParser()
    let doc = parser.parseFromString(serialized, 'text/html')
    let readabilityNode = doc.body
    let replacementNode = root.cloneNode()
    replacementNode.innerHTML = ''
    for (let innerNode of readabilityNode.childNodes) {
        serialized = new XMLSerializer().serializeToString(innerNode)
        replacementNode.innerHTML += serialized
    }
    root.innerHTML = replacementNode.innerHTML
} else if (root) {
    root.outerHTML = serialized
}
// XML replacement retains the original body node. Its
// old attributes cannot describe the emitted catalog.
if (document.body && typeof requireReplacementRoot !== 'undefined'
    && requireReplacementRoot === true && typeof expectedNativeContentFingerprint === 'string') {
    if (expectedNativeContentFingerprint.length > 0) {
        document.body.setAttribute('data-mnb-native-sidecar-content-fingerprint',
            expectedNativeContentFingerprint)
    } else {
        document.body.removeAttribute('data-mnb-native-sidecar-content-fingerprint')
    }
    if (typeof nativeBodyBootstrapAttributes === 'object'
        && nativeBodyBootstrapAttributes) {
        for (const name of ['data-mnb-reading-progress-enabled',
            'data-mnb-tracking-enabled']) {
            if (Object.prototype.hasOwnProperty.call(nativeBodyBootstrapAttributes, name)) {
                document.body.setAttribute(name, nativeBodyBootstrapAttributes[name])
            } else {
                document.body.removeAttribute(name)
            }
        }
    }
}

let existingStyle = document.getElementById('swiftuiwebview-readability-styles')
if (existingStyle) {
    existingStyle.textContent = css
} else {
    let style = document.createElement('style')
    style.id = 'swiftuiwebview-readability-styles'
    style.textContent = css
    document.head.appendChild(style)
}
const manabiStyle = document.getElementById('mnb-readability-styles')
if (manabiStyle && document.head) {
    document.head.appendChild(manabiStyle)
}
if (document.body) {
    document.body.className = bodyClassNames || 'readability-mode'
}
"""

/// Executes a prepared native child-frame replacement. The script contains
/// only shared DOM operations and reports whether its target was replaced.

let readerModeDisableInjectedStylingForEbookLayoutDiagnosis = false

func prepareHTMLForDirectLoad(_ html: String) -> String {
    var updatedHTML = html
    let markerPatterns = [
        #"data-is-next-load-in-reader-mode=['\"][^'"]*['\"]"#,
        #"data-mnb-reader-mode-available=['\"][^'"]*['\"]"#,
        #"data-mnb-reader-mode-available-for=['\"][^'"]*['\"]"#
    ]
    for pattern in markerPatterns {
        updatedHTML = updatedHTML.replacingOccurrences(
            of: pattern,
            with: "",
            options: .regularExpression
        )
    }

    if updatedHTML.range(of: "<body", options: .caseInsensitive) == nil {
        return """
        <html>
        <head></head>
        <body data-mnb-subscription-is-active="false">
        \(updatedHTML)
        </body>
        </html>
        """
    }
    if updatedHTML.range(of: #"(?i)<body\b[^>]*\bdata-mnb-subscription-is-active\s*=\s*['"]"#, options: .regularExpression) == nil,
       let bodyRange = updatedHTML.range(of: #"(?i)<body\b"#, options: .regularExpression) {
        updatedHTML.insert(contentsOf: #" data-mnb-subscription-is-active="false""#, at: bodyRange.upperBound)
    }
    return updatedHTML
}

let readerFontSizeStylePattern = #"(?i)(<body[^>]*\bstyle="[^"]*)font-size:\s*[\d.]+px"#
let readerFontSizeStyleRegex = try! NSRegularExpression(pattern: readerFontSizeStylePattern, options: .caseInsensitive)

let bodyStylePattern = #"(?i)(<body[^>]*\bstyle=")([^"]*)(")"#
let bodyStyleRegex = try! NSRegularExpression(pattern: bodyStylePattern, options: .caseInsensitive)

func rewriteManabiReaderFontSizeStyle(in htmlBytes: [UInt8], newFontSize: Double) -> [UInt8] {
    // Convert the UTF8 bytes to a String.
    guard let html = String(bytes: htmlBytes, encoding: .utf8) else {
        return htmlBytes
    }
    
    let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
    let nsHTML = html as NSString
    var updatedHtml: String
    let newFontSizeStr = "font-size: " + String(newFontSize) + "px"
    // If a font-size exists in the style, replace it.
    if let firstMatch = readerFontSizeStyleRegex.firstMatch(in: html, options: [], range: nsRange) {
        let replacement = readerFontSizeStyleRegex.replacementString(
            for: firstMatch,
            in: html,
            offset: 0,
            template: "$1" + newFontSizeStr
        )
        updatedHtml = nsHTML.replacingCharacters(in: firstMatch.range, with: replacement)
    }
    // Otherwise, if a <body ... style="..."> exists, insert the font-size.
    else if let styleMatch = bodyStyleRegex.firstMatch(in: html, options: [], range: nsRange) {
        let prefix = nsHTML.substring(with: styleMatch.range(at: 1))
        let content = nsHTML.substring(with: styleMatch.range(at: 2))
        let suffix = nsHTML.substring(with: styleMatch.range(at: 3))
        let newContent = newFontSizeStr + "; " + content
        let replacement = prefix + newContent + suffix
        updatedHtml = nsHTML.replacingCharacters(in: styleMatch.range, with: replacement)
    }
    else {
        updatedHtml = html
    }
    
    // Convert the updated HTML string back to UTF8 bytes.
    return Array(updatedHtml.utf8)
}

public func preprocessWebContentForReaderMode(
    doc: SwiftSoup.Document,
    url: URL,
    fallbackTitle: String? = nil
) throws -> SwiftSoup.Document {
    transformContentSpecificToFeed(doc: doc, url: url)
    do {
        try wireViewOriginalLinks(doc: doc, url: url)
    } catch { }

    if let fallbackTitle, !fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if let titleElement = try doc.getElementById("reader-title") {
            let currentTitleText = try titleElement.text(trimAndNormaliseWhitespace: false)
            if currentTitleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try titleElement.text(fallbackTitle)
                if let headTitle = try doc.head()?.getElementsByTag("title").first() {
                    let currentHeadTitle = try headTitle.text()
                    if currentHeadTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        try headTitle.text(fallbackTitle)
                    }
                }
            }
        }
    }
    return doc
}

nonisolated public func processForReaderMode(
    doc: SwiftSoup.Document,
    url: URL,
    contentSectionLocationIdentifier: String?,
    isEBook: Bool,
    isCacheWarmer: Bool,
    defaultTitle: String?,
    imageURL: URL?,
    injectEntryImageIntoHeader: Bool,
    defaultFontSize: CGFloat
) throws {
    // Migrate old cached versions
    // TODO: Update cache, if this is a performance issue.
    if !isEBook,
       try doc.getElementById("reader-content") == nil,
       let oldElement = try doc.getElementsByClass("reader-content").first() {
        try oldElement.attr("id", "reader-content")
        try oldElement.removeAttr("class")
    }

    // Pasted/snippet content is persisted inside the loader's mnb-snippet
    // wrapper rather than a readability reader-content wrapper. Promote that
    // wrapper before the native processor partitions text so snippets follow
    // the same segment/sidecar path as web reader content.
    if !isEBook,
       try doc.getElementById("reader-content") == nil,
       let snippetElement = try doc.getElementsByClass("mnb-snippet").first() {
        try snippetElement.attr("id", "reader-content")
        try snippetElement.removeClass("mnb-snippet")
    }

    // Saved and fallback article HTML can still have a bare heading. Wrap it
    // before presentation so tracking hydration does not change its typography.
    if !isEBook,
       let title = try doc.getElementById("reader-title"),
       title.parent()?.id() == "reader-header" {
        try title.wrap(readerTitleTrackingSectionStart + "</div>")
    }
    
    if isEBook {
        try doc.body()?.attr("data-is-ebook", "true")
        if readerModeDisableInjectedStylingForEbookLayoutDiagnosis {
            try? doc.getElementById("swiftuiwebview-readability-styles")?.remove()
            try? doc.getElementById("mnb-mark-read-buttons-visibility-style")?.remove()
            try? doc.getElementById("mnb-readability-styles")?.remove()
            try? doc.body()?.removeAttr("style")
        }
    }
    
    if !isCacheWarmer {
        if let bodyTag = doc.body() {
            markReaderSubscriptionInactiveByDefault(in: doc)
            // TODO: font size and theme set elsewhere already..?
            let readerFontSize = (UserDefaults.standard.object(forKey: "readerFontSize") as? Double) ?? defaultFontSize
            let lightModeTheme = UserDefaults.standard.string(forKey: "lightModeTheme")
                .flatMap(LightModeTheme.init(rawValue:)) ?? .white
            let darkModeTheme = UserDefaults.standard.string(forKey: "darkModeTheme")
                .flatMap(DarkModeTheme.init(rawValue:)) ?? .black
            
            var bodyStyle = "font-size: \(readerFontSize)px;"
            if !(isEBook && readerModeDisableInjectedStylingForEbookLayoutDiagnosis) {
                bodyStyle += " \(readerAdaptiveMaxWidthStyleDeclaration(readerFontSize: readerFontSize))"
                if let existingBodyStyle = try? bodyTag.attr("style"), !existingBodyStyle.isEmpty {
                    bodyStyle = "\(bodyStyle); \(existingBodyStyle)"
                }
            }
            _ = try? bodyTag.attr("style", bodyStyle)
            _ = try? bodyTag.attr("data-mnb-light-theme", lightModeTheme.rawValue)
            _ = try? bodyTag.attr("data-mnb-dark-theme", darkModeTheme.rawValue)
        }
        
        if let defaultTitle = defaultTitle, let existing = try? doc.getElementById("reader-title"), !existing.hasText() {
            do {
                try existing.html(escapeReadabilityText(defaultTitle))
            } catch { }
        }
        
        if !isEBook {
            do {
                try fixAnnoyingTitlesWithPipes(doc: doc, url: url)
            } catch { }
        }
        
        if let imageURL {
            let readerContentAlreadyHasMedia = hasReaderContentMedia(in: doc)
            let documentHasImages = try !(doc.body()?.getElementsByTag(UTF8Arrays.img).isEmpty() ?? true)
            let shouldInjectHeaderImage = (injectEntryImageIntoHeader && !readerContentAlreadyHasMedia)
                || !documentHasImages
            if shouldInjectHeaderImage,
               let header = try? doc.getElementById("reader-header"),
               (try? doc.getElementsByTag("img").array())?.contains(where: {
                   (try? $0.attr("src")) == imageURL.absoluteString
               }) != true {
                do {
                    let img = try doc.createElement("img")
                    _ = try img.attr("src", imageURL.absoluteString)
                    _ = try header.prependChild(img)
                } catch { }
            }
        }
    }
}

