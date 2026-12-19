import SwiftUI
import BigSyncKit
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

private func stripTemplateTagsForSanitize(_ html: String) -> String {
    guard html.range(of: "<template", options: .caseInsensitive) != nil else {
        return html
    }
    return html.replacingOccurrences(
        of: #"(?is)<template\b[^>]*>.*?</template>"#,
        with: "",
        options: .regularExpression
    )
}

private func sanitizeReadabilityFragment(_ html: String) -> String {
    stripTemplateTagsForSanitize(html)
}

extension URL {
    func canonicalReaderContentURLForHotfix() -> URL {
        ReaderContentLoader.getContentURL(fromLoaderURL: self) ?? self
    }

    func removingFragmentIfNeededForHotfix() -> URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false),
              components.fragment != nil else {
            return self
        }
        components.fragment = nil
        return components.url ?? self
    }
}

private func urlsMatchWithoutHashForHotfix(_ lhs: URL?, _ rhs: URL?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
        return true
    case let (.some(lhsURL), .some(rhsURL)):
        if lhsURL == rhsURL {
            return true
        }
        return lhsURL.removingFragmentIfNeededForHotfix() == rhsURL.removingFragmentIfNeededForHotfix()
    default:
        return false
    }
}

private enum ReaderModeRuntimeAuthorityError: Error {
    case unavailable
}

private func readerFontCSSValues(horizontalFamily: String) -> (
    horizontalFamily: String,
    verticalFamily: String,
    horizontalCSSValue: String,
    verticalCSSValue: String
) {
    let verticalFamily = horizontalFamily == "YuKyokasho" ? "YuKyokasho Yoko" : horizontalFamily
    return (
        horizontalFamily,
        verticalFamily,
        "'\(horizontalFamily)'",
        "'\(verticalFamily)'"
    )
}

private struct ReaderModeSharedFontCSSValues: Equatable {
    var horizontalFamily: String
    var verticalFamily: String
    var horizontalCSSValue: String
    var verticalCSSValue: String
}

private struct ReaderModeSharedFontInlinePayload {
    var combinedCSS: String
    var bootstrapScript: String
    var fontValues: ReaderModeSharedFontCSSValues
}

private struct ReaderModeSharedFontBlobPayload {
    var base64CSS: String
    var identity: String

    init(base64CSS: String, identity: String) {
        self.base64CSS = base64CSS
        self.identity = identity
    }
}

private enum ReaderModeSharedFontPayloadIdentity {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func shortSHA256Hex(for payload: String) -> String {
        let digest = SHA256.hash(data: Data(payload.utf8))
        var hex = [UInt8]()
        hex.reserveCapacity(16)
        for byte in digest.prefix(8) {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
}

private final class ReaderModeSharedFontInlinePayloadCache {
    private let lock = NSLock()
    private var cachedCSS: String?
    private var cachedFontValues: ReaderModeSharedFontCSSValues?
    private var cachedPayload: ReaderModeSharedFontInlinePayload?

    func payload(css: String, fontValues: ReaderModeSharedFontCSSValues) -> ReaderModeSharedFontInlinePayload {
        lock.lock()
        if cachedCSS == css, cachedFontValues == fontValues, let cachedPayload {
            lock.unlock()
            return cachedPayload
        }
        lock.unlock()

        let combinedCSS = readerModeSharedFontCSSWithVerticalAlias(css)
        let bootstrapScript = """
        {
        const style = document.getElementById('mnb-custom-fonts-inline');
        globalThis.manabiReaderFontCSSText = style?.textContent || '';
        globalThis.manabiReaderFontInjectionMode = 'inline';
        globalThis.manabiHorizontalFontFamilyName = \(readerModeJSONStringLiteral(fontValues.horizontalFamily));
        globalThis.manabiVerticalFontFamilyName = \(readerModeJSONStringLiteral(fontValues.verticalFamily));
        }
        """
        let payload = ReaderModeSharedFontInlinePayload(
            combinedCSS: combinedCSS,
            bootstrapScript: bootstrapScript,
            fontValues: fontValues
        )

        lock.lock()
        cachedCSS = css
        cachedFontValues = fontValues
        cachedPayload = payload
        lock.unlock()
        return payload
    }
}

private final class ReaderModeSharedFontBlobPayloadCache {
    private let lock = NSLock()
    private var cachedBase64CSS: String?
    private var cachedPayload: ReaderModeSharedFontBlobPayload?

    func payload(base64CSS: String?) -> ReaderModeSharedFontBlobPayload? {
        guard let base64CSS, !base64CSS.isEmpty else { return nil }
        lock.lock()
        if cachedBase64CSS == base64CSS, let cachedPayload {
            lock.unlock()
            return cachedPayload
        }
        lock.unlock()

        let payload = ReaderModeSharedFontBlobPayload(
            base64CSS: base64CSS,
            identity: ReaderModeSharedFontPayloadIdentity.shortSHA256Hex(for: base64CSS)
        )

        lock.lock()
        cachedBase64CSS = base64CSS
        cachedPayload = payload
        lock.unlock()
        return payload
    }
}

private let readerModeReadabilityCSS = Readability.shared.css
private let readerModeSharedFontInlinePayloadCache = ReaderModeSharedFontInlinePayloadCache()
private let readerModeSharedFontBlobPayloadCache = ReaderModeSharedFontBlobPayloadCache()
private let readerModeSharedFontFamilyRegex = try! NSRegularExpression(
    pattern: #"font-family:\s*['"]YuKyokasho['"]\s*;"#,
    options: []
)

private enum ReaderModeJSONStringByte {
    static let backspace = UInt8(ascii: "\u{08}")
    static let tab = UInt8(ascii: "\t")
    static let newline = UInt8(ascii: "\n")
    static let formFeed = UInt8(ascii: "\u{0C}")
    static let carriageReturn = UInt8(ascii: "\r")
    static let doubleQuote = UInt8(ascii: "\"")
    static let backslash = UInt8(ascii: "\\")
    static let lowercaseB = UInt8(ascii: "b")
    static let lowercaseF = UInt8(ascii: "f")
    static let lowercaseN = UInt8(ascii: "n")
    static let lowercaseR = UInt8(ascii: "r")
    static let lowercaseT = UInt8(ascii: "t")
    static let lowercaseU = UInt8(ascii: "u")
    static let digit0 = UInt8(ascii: "0")
    static let digit2 = UInt8(ascii: "2")
    static let digit8 = UInt8(ascii: "8")
    static let digit9 = UInt8(ascii: "9")
    static let utf8LineSeparator0 = UInt8(0xE2)
    static let utf8LineSeparator1 = UInt8(0x80)
    static let utf8LineSeparator2 = UInt8(0xA8)
    static let utf8ParagraphSeparator2 = UInt8(0xA9)
    static let hexDigits = Array("0123456789ABCDEF".utf8)
}

private func readerModeJSONStringLiteral(_ string: String) -> String {
    let source = string.utf8
    var literal = [UInt8]()
    literal.reserveCapacity(source.count + 2)
    literal.append(ReaderModeJSONStringByte.doubleQuote)

    var index = source.startIndex
    while index < source.endIndex {
        let byte = source[index]
        switch byte {
        case ReaderModeJSONStringByte.backspace:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseB)
        case ReaderModeJSONStringByte.tab:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseT)
        case ReaderModeJSONStringByte.newline:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseN)
        case ReaderModeJSONStringByte.formFeed:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseF)
        case ReaderModeJSONStringByte.carriageReturn:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseR)
        case ReaderModeJSONStringByte.doubleQuote, ReaderModeJSONStringByte.backslash:
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(byte)
        case 0x00...0x1F:
            appendReaderModeJSONUnicodeEscape(byte, to: &literal)
        case ReaderModeJSONStringByte.utf8LineSeparator0
            where readerModeJSONLineOrParagraphSeparatorThirdByte(in: source, at: index) != nil:
            let separatorThirdByte = readerModeJSONLineOrParagraphSeparatorThirdByte(in: source, at: index)!
            literal.append(ReaderModeJSONStringByte.backslash)
            literal.append(ReaderModeJSONStringByte.lowercaseU)
            literal.append(ReaderModeJSONStringByte.digit2)
            literal.append(ReaderModeJSONStringByte.digit0)
            literal.append(ReaderModeJSONStringByte.digit2)
            literal.append(separatorThirdByte == ReaderModeJSONStringByte.utf8LineSeparator2
                           ? ReaderModeJSONStringByte.digit8
                           : ReaderModeJSONStringByte.digit9)
            index = source.index(index, offsetBy: 2)
        default:
            literal.append(byte)
        }
        source.formIndex(after: &index)
    }

    literal.append(ReaderModeJSONStringByte.doubleQuote)
    return String(decoding: literal, as: UTF8.self)
}

private func readerModeJSONLineOrParagraphSeparatorThirdByte(
    in source: String.UTF8View,
    at index: String.UTF8View.Index
) -> UInt8? {
    let secondIndex = source.index(after: index)
    guard secondIndex < source.endIndex,
          source[secondIndex] == ReaderModeJSONStringByte.utf8LineSeparator1 else {
        return nil
    }
    let thirdIndex = source.index(after: secondIndex)
    guard thirdIndex < source.endIndex,
          source[thirdIndex] == ReaderModeJSONStringByte.utf8LineSeparator2
            || source[thirdIndex] == ReaderModeJSONStringByte.utf8ParagraphSeparator2 else {
        return nil
    }
    return source[thirdIndex]
}

private func appendReaderModeJSONUnicodeEscape(_ byte: UInt8, to output: inout [UInt8]) {
    output.append(ReaderModeJSONStringByte.backslash)
    output.append(ReaderModeJSONStringByte.lowercaseU)
    output.append(ReaderModeJSONStringByte.digit0)
    output.append(ReaderModeJSONStringByte.digit0)
    output.append(ReaderModeJSONStringByte.hexDigits[Int(byte >> 4)])
    output.append(ReaderModeJSONStringByte.hexDigits[Int(byte & 0xF)])
}

private func readerModeSharedFontCSSWithVerticalAlias(_ css: String) -> String {
    let fullRange = NSRange(css.startIndex..<css.endIndex, in: css)
    let yokoCSS = readerModeSharedFontFamilyRegex.stringByReplacingMatches(
        in: css,
        options: [],
        range: fullRange,
        withTemplate: "font-family: 'YuKyokasho Yoko';"
    )
    return yokoCSS == css ? css : css + "\n" + yokoCSS
}

private func armReaderFontFirstPaint(in doc: SwiftSoup.Document, horizontalFamily: String) throws -> Bool {
    guard let root = try doc.select("html").first(), let head = doc.head(), let body = doc.body() else { return false }
    let fontValues = readerFontCSSValues(horizontalFamily: horizontalFamily)
    let fontStyle = [
        "--mnb-content-font": fontValues.horizontalCSSValue,
        "--mnb-content-vertical-font": fontValues.verticalCSSValue,
    ]
    for element in [root, body] {
        try element.attr("style", readerModeStyleDeclaration(
            try element.attr("style"),
            additions: fontStyle
        ))
    }
    let style = try doc.createElement("style")
    try style.text(#"html[data-mnb-font-first-paint="pending"] body { opacity: 0 !important; }"#)
    try head.appendChild(style)
    try root.attr("data-mnb-font-pending", "1")
    try root.attr("data-mnb-font-ready", "0")
    try root.attr("data-mnb-font-first-paint", "pending")
    return true
}

internal func upsertDeferredSharedReaderFontGate(in doc: SwiftSoup.Document) throws {
    let gateCSS = """
    html[data-mnb-font-pending="1"] body.readability-mode {
        visibility: hidden !important;
    }
    """

    let htmlElement = try doc.getElementsByTag("html").first()
    try htmlElement?.attr("data-mnb-font-pending", "1")
    try htmlElement?.attr("data-mnb-font-ready", "0")

    if let existingStyle = try doc.getElementById("mnb-custom-font-gate") {
        try existingStyle.text(gateCSS)
        return
    }

    let styleElement = try doc.createElement("style")
    try styleElement.attr("id", "mnb-custom-font-gate")
    try styleElement.text(gateCSS)

    if let head = doc.head() {
        try head.appendChild(styleElement)
        return
    }

    if let html = try doc.getElementsByTag("html").first() {
        try html.prepend("<head></head>")
        if let head = doc.head() {
            try head.appendChild(styleElement)
            return
        }
    }

    try doc.appendChild(styleElement)
}

internal func upsertInlineSharedReaderFontCSS(
    _ css: String,
    in doc: SwiftSoup.Document,
    horizontalFontFamily: String = "YuKyokasho"
) throws {
    guard !css.isEmpty else { return }
    let rawFontValues = readerFontCSSValues(horizontalFamily: horizontalFontFamily)
    let payload = readerModeSharedFontInlinePayloadCache.payload(
        css: css,
        fontValues: ReaderModeSharedFontCSSValues(
            horizontalFamily: rawFontValues.horizontalFamily,
            verticalFamily: rawFontValues.verticalFamily,
            horizontalCSSValue: rawFontValues.horizontalCSSValue,
            verticalCSSValue: rawFontValues.verticalCSSValue
        )
    )
    let fontValues = payload.fontValues

    let head: Element
    if let existingHead = doc.head() {
        head = existingHead
    } else if let html = try doc.getElementsByTag("html").first() {
        try html.prepend("<head></head>")
        if let insertedHead = doc.head() {
            head = insertedHead
        } else {
            head = try doc.appendElement("head")
        }
    } else {
        head = try doc.appendElement("head")
    }

    let styleElement: Element
    if let existingStyle = try doc.getElementById("mnb-custom-fonts-inline") {
        styleElement = existingStyle
    } else {
        styleElement = try doc.createElement("style")
        try styleElement.attr("id", "mnb-custom-fonts-inline")
        try head.appendChild(styleElement)
    }
    try styleElement.attr("data-mnb-font-source", "inline")
    try styleElement.text(payload.combinedCSS)

    let scriptElement: Element
    if let existingScript = try doc.getElementById("mnb-custom-fonts-inline-bootstrap") {
        scriptElement = existingScript
    } else {
        scriptElement = try doc.createElement("script")
        try scriptElement.attr("id", "mnb-custom-fonts-inline-bootstrap")
        try head.appendChild(scriptElement)
    }
    try scriptElement.text(payload.bootstrapScript)

    if let htmlElement = try doc.getElementsByTag("html").first() {
        try htmlElement.attr("data-mnb-horizontal-font-family", fontValues.horizontalFamily)
        try htmlElement.attr("data-mnb-vertical-font-family", fontValues.verticalFamily)
        try htmlElement.attr("data-mnb-injected-font-family", fontValues.horizontalFamily)
        try htmlElement.attr("data-mnb-font-injected", "1")
        let existingStyle = (try? htmlElement.attr("style")) ?? ""
        try htmlElement.attr("style", readerModeStyleDeclaration(
            existingStyle,
            additions: [
                "--mnb-content-font": fontValues.horizontalCSSValue,
                "--mnb-content-vertical-font": fontValues.verticalCSSValue,
            ]
        ))
    }
    if let bodyElement = doc.body() {
        let existingStyle = (try? bodyElement.attr("style")) ?? ""
        try bodyElement.attr("style", readerModeStyleDeclaration(
            existingStyle,
            additions: [
                "--mnb-content-font": fontValues.horizontalCSSValue,
                "--mnb-content-vertical-font": fontValues.verticalCSSValue,
            ]
        ))
    }
}

private func readerModeStyleDeclaration(
    _ style: String,
    additions: [String: String]
) -> String {
    var declarations: [(String, String)] = []
    let existingDeclarations = style
        .split(separator: ";")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    let additionKeys = Set(additions.keys.map { $0.lowercased() })
    for declaration in existingDeclarations {
        guard let separator = declaration.firstIndex(of: ":") else {
            declarations.append((declaration, ""))
            continue
        }
        let name = declaration[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
        if additionKeys.contains(name.lowercased()) {
            continue
        }
        let value = declaration[declaration.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
        declarations.append((name, value))
    }
    for (name, value) in additions.sorted(by: { $0.key < $1.key }) {
        declarations.append((name, value))
    }
    return declarations
        .map { name, value in
            value.isEmpty ? "\(name);" : "\(name): \(value);"
        }
        .joined(separator: " ")
}

private let readabilityViewportMetaContent = "width=device-width, user-scalable=no, minimum-scale=1.0, maximum-scale=1.0, initial-scale=1.0"
private let readabilityBylinePrefixRegex = try! NSRegularExpression(pattern: "^(by|par)\\s+", options: [.caseInsensitive])
private let readerContentPublicationDateFallbackFormatter: DateFormatter = {
    ReaderDateFormatter.makeAbsoluteFormatter(dateStyle: .short)
}()
private let readabilityClassesToPreserve: [String] = [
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

private enum SwiftReadabilityProcessingOutcome {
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

private struct SwiftReadabilityProcessingResult {
    let outputHTML: String
}

private func normalizeReadabilityBodyOrder(_ doc: SwiftSoup.Document) {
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

private func hasReaderContentMedia(in doc: SwiftSoup.Document) -> Bool {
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

private enum ReadabilityHTMLEscapeBytes {
    static let ampersand = UInt8(ascii: "&")
    static let lessThan = UInt8(ascii: "<")
    static let greaterThan = UInt8(ascii: ">")
    static let quotationMark = UInt8(ascii: "\"")
    static let ampersandEntity = Array("&amp;".utf8)
    static let lessThanEntity = Array("&lt;".utf8)
    static let greaterThanEntity = Array("&gt;".utf8)
    static let quotationMarkEntity = Array("&quot;".utf8)
}

private func escapeReadabilityUTF8(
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

private func escapeReadabilityText(_ raw: String) -> String {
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

private func escapeReadabilityHTMLAttribute(_ raw: String) -> String {
    escapeReadabilityText(raw)
}

private func normalizeReadabilityBylineText(_ rawByline: String) -> String {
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

private func isInternalReaderURL(_ url: URL) -> Bool {
    url.scheme == "internal" && url.host == "local"
}

private struct ReaderContentPublicationDateSnapshot: Sendable {
    let publicationDate: Date
    let displayAbsolutePublicationDate: Bool
    let contentType: String
}

private struct ReaderContentRenderSnapshot: Equatable, Sendable {
    let url: URL
    let title: String
    let isTitlePrefixOfContent: Bool

    @MainActor init(content: any ReaderContentProtocol) {
        url = content.url
        title = content.title
        isTitlePrefixOfContent = content.isTitlePrefixOfContent
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url
            && lhs.title.utf8.elementsEqual(rhs.title.utf8)
            && lhs.isTitlePrefixOfContent == rhs.isTitlePrefixOfContent
    }
}

private struct PreparedSnippetRender: Sendable {
    let metadata: ReaderContentRenderSnapshot
    let html: String
}

private func formattedReaderContentPublicationDate(_ snapshot: ReaderContentPublicationDateSnapshot) -> String {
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
    for content: any ReaderContentProtocol
) async -> String? {
    if !(content is HistoryRecord),
       (content.displayPublicationDate || content.isPhysicalMedia),
       let publicationDate = content.publicationDate {
        return formattedReaderContentPublicationDate(
            ReaderContentPublicationDateSnapshot(
                publicationDate: publicationDate,
                displayAbsolutePublicationDate: content.displayAbsolutePublicationDate,
                contentType: String(describing: type(of: content))
            )
        )
    }
    return await readerContentPublicationDateFallback(for: content.url)
}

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
                <h1 id="reader-title">\(resolvedTitle)</h1>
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

private func stripRuntimeReadabilityAssets(from html: String) -> String {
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

private func readabilitySubstringCount(_ needle: String, in haystack: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    var count = 0
    var searchRange = haystack.startIndex..<haystack.endIndex
    while let range = haystack.range(of: needle, options: [.caseInsensitive], range: searchRange) {
        count += 1
        searchRange = range.upperBound..<haystack.endIndex
    }
    return count
}

private func looksLikeStaleCachedCanonicalReadabilityHTML(_ html: String, url: URL) -> Bool {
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

private func normalisedReadabilityTitle(_ raw: String?) -> String? {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed.truncate(36)
}

private func legacyFlattenedReadabilityTitle(
    in element: SwiftSoup.Element?, differingFrom heading: String
) -> String? {
    guard let element,
          let flattened = normalisedReadabilityTitle(try? element.text()),
          flattened != heading,
          (try? element.select("ruby rt, ruby rtc").first()) != nil else { return nil }
    return flattened
}

private func firstArticleHeading(in document: SwiftSoup.Document, excluding title: SwiftSoup.Element?) -> String? {
    guard let headings = try? document.getElementsByTag("h1") else { return nil }
    for heading in headings where heading !== title {
        if let text = trimmedNonEmptyReadabilityText(readerHeadingTextWithoutRuby(heading)) {
            return text
        }
    }
    return nil
}

internal func titleFromReadabilityHTML(_ html: String) -> String? {
    if let doc = try? SwiftSoup.parse(html),
       let title = titleFromReadabilityDocument(doc) {
        return title
    }

    let stripped = html.strippingHTML().trimmingCharacters(in: .whitespacesAndNewlines)
    guard !stripped.isEmpty else { return nil }
    let candidate = stripped.components(separatedBy: "\n").first ?? stripped
    return normalisedReadabilityTitle(candidate)
}

private func readerHeadingTextWithoutRuby(
    _ heading: SwiftSoup.Element?,
    trimAndNormaliseWhitespace: Bool = true
) -> String? {
    guard let copy = heading?.copy() as? SwiftSoup.Element else { return nil }
    // Annotations belong to the rendered heading, not its saved plain title.
    guard (try? copy.select("rt, rp, rtc").remove()) != nil else { return nil }
    return try? copy.text(trimAndNormaliseWhitespace: trimAndNormaliseWhitespace)
}

/// Preserve prepared lookup identities and ruby when the saved snippet title
/// is unchanged after native preparation and sidecar publication.
@discardableResult
internal func updateSnippetReaderTitleIfNeeded(
    in document: SwiftSoup.Document,
    title: String
) throws -> Bool {
    guard let heading = try document.getElementById("reader-title") else { return false }
    if let preparedTitle = readerHeadingTextWithoutRuby(heading, trimAndNormaliseWhitespace: false),
       preparedTitle.utf8.elementsEqual(title.utf8)
        || preparedTitle.trimmingCharacters(in: .newlines).utf8.elementsEqual(title.utf8) {
        return false
    }
    try heading.text(title)
    return true
}

internal func titleFromReadabilityDocument(_ doc: SwiftSoup.Document) -> String? {
    let heading = try? doc.getElementById("reader-title")
    if let title = normalisedReadabilityTitle(readerHeadingTextWithoutRuby(heading)) {
        return title
    }

    if let alternative = firstArticleHeading(in: doc, excluding: heading) {
        return normalisedReadabilityTitle(alternative)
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

private func bodyTextExcludingReaderContent(from body: SwiftSoup.Element) -> String? {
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

private func canHaveReadabilityContent(for url: URL) -> Bool {
    if url.absoluteString == "about:blank" || url.isEBookURL {
        return false
    }
    return url.scheme?.lowercased() != "about"
}

private func ensureReadabilityBodyExists(_ html: String) -> String {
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

private func stripTemplateTagsForReadability(_ html: String) -> String {
    guard html.range(of: "<template", options: .caseInsensitive) != nil else {
        return html
    }
    return html.replacingOccurrences(
        of: #"(?is)<template\b[^>]*>.*?</template>"#,
        with: "",
        options: .regularExpression
    )
}

private func trimmedNonEmptyReadabilityText(_ raw: String?) -> String? {
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

func rebuildCanonicalStoredReadabilityHTML(html: String, contentURL: URL, storedTitle: String?) -> String? {
    rebuildCanonicalSnippetReadabilityHTML(
        html: html,
        contentURL: contentURL,
        fallbackTitle: nil,
        preferredTitle: storedTitle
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

private func rebuildCanonicalSnippetReadabilityHTML(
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

    // A list title generated from this heading may be truncated or include
    // legacy ruby readings. A distinct saved title is an explicit override.
    var savedTitle = trimmedNonEmptyReadabilityText(fallbackTitle)
    if let saved = savedTitle, let heading = normalisedReadabilityTitle(extractedTitle),
       saved == heading || saved == legacyFlattenedReadabilityTitle(in: titleElement, differingFrom: heading) {
        savedTitle = extractedTitle
    }
    let resolvedTitle = trimmedNonEmptyReadabilityText(preferredTitle)
        ?? savedTitle
        ?? extractedTitle
        ?? firstArticleHeading(in: document, excluding: titleElement)
        ?? trimmedNonEmptyReadabilityText(try? document.title())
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
private func locallyRetrievableReaderHTML(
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

private func propagateReaderModeDefaults(
    for url: URL,
    primaryKey: String,
    primaryClassName: String,
    storage: ReaderContentLoader.ReaderModePropagationStorage,
    readabilityHTML: String,
    fallbackTitle: String?,
    derivedTitle: String?,
    articleTitleSourceHTML: String?,
    originalTitle: String,
    processingAccount: ReaderModeProcessingAccount?,
    permitsCommit: @escaping @Sendable () -> Bool
) async {
    guard !url.isSnippetURL, permitsCommit(), !Task.isCancelled else { return }
    let storageReadabilityHTML = stripRuntimeReadabilityAssets(from: readabilityHTML)
    let articleTitle = articleTitleSourceHTML.flatMap(readerArticleTitleEvidence(from:))
    let resolvedTitle = articleTitleSourceHTML == nil
        ? (derivedTitle ?? titleFromReadabilityHTML(storageReadabilityHTML) ?? fallbackTitle)
        : articleTitle?.heading
    let replacement = articleTitle?.replacement(for: originalTitle)
    do {
        try await ReaderContentLoader.propagateReaderModeDefaults(
            for: url,
            excludingPrimaryKey: primaryKey,
            primaryClassName: primaryClassName,
            storage: storage,
            readabilityHTML: storageReadabilityHTML,
            resolvedTitle: resolvedTitle,
            legacyFlattenedTitle: articleTitle?.legacyFlattenedTitle,
            primaryTitleUpdate: replacement.map { (expected: originalTitle, replacement: $0) },
            account: processingAccount.map { (access: $0.access, snapshot: $0.snapshot) },
            permitsCommit: permitsCommit
        )
    } catch {
        // Related-record propagation cannot publish a retired render.
    }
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
public typealias ReaderModeFrameContentReplacement = @MainActor (
    String, [String: any Sendable]
) async throws -> Bool

@MainActor
@Perceptible
public final class ReaderModeLoadingState {
    public struct Snapshot: Equatable {
        public var isReaderModeLoading: Bool
        public var lastRenderedURL: URL?
        public var expectedSyntheticReaderLoaderURL: URL?
        public var pendingReaderModeURL: URL?

        public static let empty = Snapshot(
            isReaderModeLoading: false,
            lastRenderedURL: nil,
            expectedSyntheticReaderLoaderURL: nil,
            pendingReaderModeURL: nil
        )

        public var hasRenderedReadabilityContent: Bool {
            lastRenderedURL != nil
        }
    }

    public private(set) var snapshot: Snapshot = .empty

    public init() {}

    public var isReaderModeLoading: Bool { snapshot.isReaderModeLoading }
    public var lastRenderedURL: URL? { snapshot.lastRenderedURL }
    public var expectedSyntheticReaderLoaderURL: URL? { snapshot.expectedSyntheticReaderLoaderURL }
    public var pendingReaderModeURL: URL? { snapshot.pendingReaderModeURL }
    public var hasRenderedReadabilityContent: Bool { snapshot.hasRenderedReadabilityContent }

    fileprivate func set(
        isReaderModeLoading: Bool,
        lastRenderedURL: URL?,
        expectedSyntheticReaderLoaderURL: URL?,
        pendingReaderModeURL: URL?
    ) {
        snapshot = Snapshot(
            isReaderModeLoading: isReaderModeLoading,
            lastRenderedURL: lastRenderedURL,
            expectedSyntheticReaderLoaderURL: expectedSyntheticReaderLoaderURL,
            pendingReaderModeURL: pendingReaderModeURL
        )
    }
}

func readerModeRenderGenerationIsCurrent(
    activeGeneration: UUID?,
    expectedGeneration: UUID,
    taskIsCancelled: Bool
) -> Bool {
    !taskIsCancelled && activeGeneration == expectedGeneration
}

func readerModeReadyGenerationIsCurrent(
    activeGeneration: UUID?,
    completedGeneration: UUID?,
    reportedGeneration: UUID?
) -> Bool {
    if let activeGeneration {
        return reportedGeneration == activeGeneration
    }
    if let completedGeneration {
        return reportedGeneration == completedGeneration
    }
    return reportedGeneration == nil
}

/// The account that initiated one foreground render, captured before suspension.
/// Core consumes this same value through admission retries and native publication.
@_spi(ReaderProcessing)
public struct ReaderModeProcessingAccount: Sendable {
    public let access: AccountSessionAccess
    public let snapshot: AccountSessionSnapshot

    public init(access: AccountSessionAccess) {
        self.access = access
        snapshot = access.snapshot
    }

    public var isCurrent: Bool {
        snapshot.identity != .transitioning && access.snapshot == snapshot
    }
}

@_spi(ReaderProcessing)
public enum ReaderModeProcessingAccountContext {
    @TaskLocal public static var account: ReaderModeProcessingAccount?
}

@MainActor
public class ReaderModeViewModel: ObservableObject {
    public var readerFileManager: ReaderFileManager?
    // Narrow asynchronous collaborators let native tests suspend the actual
    // routing/render caller while retaining real managed content rows.
    internal var readerLocalHTMLLoader: (@MainActor (any ReaderContentProtocol) async throws -> String?)?
    internal var readerPublicationDateLoader: (@MainActor (URL) async -> String?)?
    internal var swiftReadabilityProcessor: (@MainActor (String, URL, String?, Int) async -> String?)?
#if DEBUG
    internal var readerDocumentDispatchedForTesting: (@MainActor () async -> Void)?
    internal var readerModePropagationTaskScheduledForTesting: (@MainActor (Task<Void, Never>) -> Void)?
#endif

    internal func waitForReaderModeRender(for url: URL) async {
        let task = activeRendersByURL[canonicalRenderKey(url)]?.task
        await task?.value
    }

    // Tests retain the exact predecessor before replacement removes its slot.
    // Waiting through the URL registry afterward could observe a successor or nil.
    internal func readerModeRenderTaskForTesting(for url: URL) -> Task<Void, Never>? {
        activeRendersByURL[canonicalRenderKey(url)]?.task
    }
    private var isBatchingProcessingDependencyChanges = false
    internal private(set) var processingDependencyRevision: UInt64 = 0
    private func processingDependencyWillChange() {
        guard !isBatchingProcessingDependencyChanges else { return }
        processingDependencyRevision &+= 1
        objectWillChange.send()
    }

    /// Publishes one observable-object change for a logically atomic dependency
    /// installation. ReaderWebView uses that publication to bind the complete
    /// configuration to its URL-scheme handler instead of rebinding once per closure.
    public func performBatchProcessingDependencyUpdate(_ update: () -> Void) {
        guard !isBatchingProcessingDependencyChanges else {
            update()
            return
        }
        isBatchingProcessingDependencyChanges = true
        defer { isBatchingProcessingDependencyChanges = false }
        processingDependencyRevision &+= 1
        objectWillChange.send()
        update()
    }

    public var ebookProcessedTextCacheReader: EbookProcessedTextCacheReader? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookProcessingVariantProvider: EbookProcessingVariantProvider? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookSectionPresentationProvider: EbookSectionPresentationProvider? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var nativeEbookSectionPrewarmer: ((URL, String, Bool) async throws -> EBookNativeSectionPrewarmResult)? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var processReadabilityContent: ((String, URL, URL?, Bool, Bool, String?, ((SwiftSoup.Document) async -> SwiftSoup.Document)) async throws -> SwiftSoup.Document)? = nil {
        willSet { processingDependencyWillChange() }
    }
    /// Re-admits native segment authority when a persisted snippet already has
    /// canonical markup. A failed admission causes the caller to regenerate
    /// semantic content through its current readability processor.
    public var republishReaderModeRuntimeAuthority: ((SwiftSoup.Document, URL, URL?) async -> Bool)? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var processHTMLDocument: EbookHTMLDocumentProcessor? = nil {
        willSet { processingDependencyWillChange() }
    }
    /// The host's causal account boundary, retained by active and completed renders.
    /// Hosts without account state may leave this unset.
    public var readerAccountSessionAccess: AccountSessionAccess? {
        willSet {
            if newValue?.boundaryID != readerAccountSessionAccess?.boundaryID {
                // Replacing the host Session retires work even when both
                // snapshots happen to have the same user and generation.
                for render in activeRendersByURL.values {
                    render.task.cancel()
                    render.progressSource?.retire()
                }
                completedRenderOwner?.progressSource?.retire()
            }
        }
    }

    public var processHTMLBytes: (([UInt8], Bool) async -> [UInt8])? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var processHTML: ((String, Bool) async -> String)? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var navigator: WebViewNavigator?
    public var defaultFontSize: Double?
    /// In-memory presentation state supplied by the app's settings owner.
    public var readerFontFamilyName = "YuKyokasho"
    public var readerFontAvailabilityRevisionProvider: @MainActor () -> UInt64 = { 0 }
    @Published public var sharedFontCSSBase64: String?
    @Published public var sharedFontCSSBase64Provider: (() async -> String?)?
    @Published public var sharedReaderFontAsset: SharedReaderFontAsset?
    public var readerModeLoadCompletionHandler: ((URL) -> Void)?
    /// Native handoff for replacing a child document in place. The original
    /// caller binding, exact target and processed native fingerprint survive
    /// processing. The returned dispatcher runs after the final render gates;
    /// missing preparation or a false replacement withdraws the render.
    /// Nil keeps the default page-world replacement behavior.
    public var readerModeWillReplaceFrameContent: (@MainActor (
        WebViewScriptCaller, WebViewScriptCaller.JavaScriptBindingToken,
        WKFrameInfo, URL, URL, String
    ) async -> ReaderModeFrameContentReplacement?)?
    
    @Published public var isReaderMode = false
    public struct PreparationFailure: Identifiable, Equatable {
        public let id: UUID
        public let message: String
    }

    @Published public private(set) var preparationFailure: PreparationFailure?
    private var preparationFailureIsCurrent: (@MainActor () -> Bool)?
    private var preparationRetry: (@MainActor () -> Void)?

    /// Presentation and action share the original selection/account fence.
    public func currentPreparationFailure() -> PreparationFailure? {
        guard preparationFailureIsCurrent?() == true else { return nil }
        return preparationFailure
    }

    public func retryPreparation(failureID: UUID) {
        guard preparationFailure?.id == failureID,
              preparationFailureIsCurrent?() == true,
              let retry = preparationRetry else { return }
        clearPreparationFailure()
        retry()
    }

    private func clearPreparationFailure() {
        preparationFailure = nil
        preparationFailureIsCurrent = nil
        preparationRetry = nil
    }

    private func failPreparation(
        for url: URL, generation: UUID, readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller
    ) {
        guard let originatingContentIsCurrent = activeRendersByURL[canonicalRenderKey(url)]?.originatingContentIsCurrent,
              originatingContentIsCurrent(), isCurrentRender(for: url, generation: generation) else { return }
        cancelReaderModeLoad(for: url, readerContent: readerContent)
        navigator?.forceClearLoadingIndicators(reason: "readerMode.preparationFailed", pageURL: url)
        let failedBinding = scriptCaller.currentJavaScriptBindingToken
        preparationFailureIsCurrent = { [weak scriptCaller] in
            guard let scriptCaller else { return false }
            return originatingContentIsCurrent()
                && scriptCaller.currentJavaScriptBindingToken == failedBinding
        }
        preparationRetry = { [weak self, weak readerContent] in
            guard let self, let readerContent else { return }
            self.showReaderView(readerContent: readerContent, scriptCaller: scriptCaller)
        }
        preparationFailure = PreparationFailure(
            id: UUID(),
            message: "Reader preparation failed. Check your connection and available storage, then try again."
        )
    }

    public let loadingState = ReaderModeLoadingState()
    @Published public var isReaderModeLoading = false {
        didSet { updateLoadingStateSnapshot() }
    }
    private var pendingReaderModeLoading: Bool?
    @Published public private(set) var lastRenderedURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    private var lastRenderedTargetURL: URL?
    private var isPublishingLastRenderedURL = false
    @Published public private(set) var expectedSyntheticReaderLoaderURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    private struct SyntheticReaderLoaderExpectation {
        let receipt: UUID
        let url: URL?
    }
    private var syntheticReaderLoaderExpectation = SyntheticReaderLoaderExpectation(receipt: UUID(), url: nil)
    private var isPublishingSyntheticReaderLoaderExpectation = false
    private var authoritativeSyntheticReaderLoaderURL: URL? { syntheticReaderLoaderExpectation.url }
    @Published public private(set) var pendingReaderModeURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    private var pendingReaderModeTargetURL: URL?
    private var isPublishingPendingReaderModeURL = false
    private var readerModeLoadRevision: UInt64 = 0
    @Published var readabilityContent: String? = nil
    @Published var readabilityContainerSelector: String? = nil
    @Published var readabilityContainerFrameInfo: WKFrameInfo? = nil
    @Published var readabilityFrames = Set<WKFrameInfo>()

    public var hasRenderedReadabilityContent: Bool { lastRenderedTargetURL != nil }

    private func updateLoadingStateSnapshot() {
        loadingState.set(
            isReaderModeLoading: pendingReaderModeLoading ?? isReaderModeLoading,
            lastRenderedURL: lastRenderedTargetURL,
            expectedSyntheticReaderLoaderURL: authoritativeSyntheticReaderLoaderURL,
            pendingReaderModeURL: pendingReaderModeTargetURL
        )
    }

    public func shouldIgnoreHideNavigationDueToScrollForNativeWebChrome(
        pageURL: URL,
        contentURL: URL?
    ) -> Bool {
        false
    }

    public func effectiveHideNavigationDueToScrollForNativeWebChrome(
        _ hidden: Bool,
        pageURL: URL,
        contentURL: URL?
    ) -> Bool {
        shouldIgnoreHideNavigationDueToScrollForNativeWebChrome(pageURL: pageURL, contentURL: contentURL)
            ? false
            : hidden
    }
    
//    @Published var contentRules: String? = nil

    @AppStorage("lightModeTheme") private var lightModeTheme: LightModeTheme = .white
    @AppStorage("darkModeTheme") private var darkModeTheme: DarkModeTheme = .black
    private var lastFallbackLoaderURL: URL?

    // The navigator receiving a committed loader can differ from the host's
    // current navigator by the time a suspended preparation finishes.
    @MainActor
    private struct RenderProgressSource {
        weak var navigator: WebViewNavigator?
        let id: UUID

        var canContinue: Bool { navigator?.canContinueReaderModeNavigation(from: id) == true }
        func retire() { navigator?.retireReaderModeProgressSource(id) }
        func complete() { navigator?.completeReaderModeProgressSource(id) }
    }

    private struct CompletedRenderOwner {
        let key: String
        let generation: UUID
        let loadRevision: UInt64
        let accountSession: AccountSessionSnapshot?
        let accountBoundaryID: AccountSessionBoundaryID?
        let progressSource: RenderProgressSource?
        var contentIsCurrent: (@MainActor () -> Bool)? = nil
        var awaitsFontFirstPaint = false
        weak var navigator: WebViewNavigator?
        let navigationIntent: WebViewNavigator.NavigationIntent
        var issuedDataNavigation: WebViewNavigator.IssuedDataNavigationIdentity? = nil

        @MainActor
        func ownsNavigation(in candidate: WebViewNavigator) -> Bool {
            guard navigator === candidate else { return false }
            // Main-frame policy advances the resolver intent even for our
            // own HTML. Only the exact issued load survives that callback.
            if let issuedDataNavigation {
                return candidate.isCurrent(issuedDataNavigation)
            }
            return candidate.isCurrent(navigationIntent)
        }
    }

    private struct ActiveRender {
        let task: Task<Void, Never>
        let generation: UUID
        let loadRevision: UInt64
        let originatingContentIsCurrent: @MainActor () -> Bool
        var hasDispatchedHTML = false
        weak var navigator: WebViewNavigator?
        let navigationIntent: WebViewNavigator.NavigationIntent
        let accountSession: AccountSessionSnapshot?
        let accountBoundaryID: AccountSessionBoundaryID?
        let progressSource: RenderProgressSource?
    }

    private var activeRendersByURL: [String: ActiveRender] = [:]
    private var completedRenderOwner: CompletedRenderOwner?
    private struct ReaderDocumentReadinessID: Equatable {
        let generation: UUID
        let binding: WebViewScriptCaller.JavaScriptBindingToken?
    }

    private var publishingReaderDocumentReadiness: ReaderDocumentReadinessID?
    private var settledReaderDocumentReadiness: ReaderDocumentReadinessID?

//    private var contentRulesForReadabilityLoading = """
//    [\(["image", "style-sheet", "font", "media", "popup", "svg-document", "websocket", "other"].map {
//        """
//        {
//             "trigger": {
//                 "url-filter": ".*",
//                 "resource-type": ["\($0)"]
//             },
//             "action": {
//                 "type": "block"
//             }
//         }
//        """
//    } .joined(separator: ", "))
//    ]
//    """
    
    internal func readerModeLoading(_ isLoading: Bool) {
        if pendingReaderModeLoading != nil {
            pendingReaderModeLoading = isLoading
            return
        }
        guard isLoading != isReaderModeLoading else { return }
        pendingReaderModeLoading = isLoading
        defer { pendingReaderModeLoading = nil }
        while let target = pendingReaderModeLoading, target != isReaderModeLoading {
            isReaderModeLoading = target
            if target, pendingReaderModeLoading == target, !isReaderMode {
                updateLastRenderedURL(nil)
            }
        }
    }

    @MainActor
    public func beginReaderModeLoad(for url: URL, suppressSpinner: Bool = false) {
        readerModeLoadRevision &+= 1
        let revision = readerModeLoadRevision
        clearPreparationFailure()
        guard readerModeLoadRevision == revision else { return }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let pendingMatches = pendingKeysMatch(pendingReaderModeTargetURL, canonicalURL)
        if !pendingMatches {
            expectedSyntheticReaderNavigation = nil
            if let expectedSyntheticReaderLoaderURL = authoritativeSyntheticReaderLoaderURL,
               !urlsMatchWithoutHashForHotfix(expectedSyntheticReaderLoaderURL, canonicalURL) {
                publishSyntheticReaderLoaderExpectation(for: nil)
                guard readerModeLoadRevision == revision else { return }
            }
            updatePendingReaderModeURL(canonicalURL)
            guard readerModeLoadRevision == revision else { return }
            lastFallbackLoaderURL = nil
        }
        if let rendered = lastRenderedTargetURL, !pendingKeysMatch(rendered, canonicalURL) {
            updateLastRenderedURL(nil)
            guard readerModeLoadRevision == revision else { return }
        }
        if !suppressSpinner {
            readerModeLoading(true)
        }
    }

    @MainActor
    public func cancelReaderModeLoad(for url: URL? = nil) {
        if let url, let pendingReaderModeTargetURL, !pendingKeysMatch(pendingReaderModeTargetURL, url) {
            return
        }
        readerModeLoadRevision &+= 1
        let revision = readerModeLoadRevision
        clearPreparationFailure()
        guard readerModeLoadRevision == revision else { return }
        let completedURL = pendingReaderModeTargetURL ?? url ?? lastRenderedTargetURL
        if let url {
            cancelActiveRender(for: url)
        } else {
            cancelOtherActiveRenders(except: nil)
        }
        updatePendingReaderModeURL(nil)
        guard readerModeLoadRevision == revision else { return }
        _ = publishSyntheticReaderLoaderExpectation(for: nil)
        guard readerModeLoadRevision == revision else { return }
        expectedSyntheticReaderNavigation = nil
        updateLastRenderedURL(nil)
        guard readerModeLoadRevision == revision else { return }
        if let completedURL,
           completedRenderOwner?.key == canonicalRenderKey(completedURL) {
            retireCompletedRender()
        }
        readerModeLoading(false)
    }

    /// Cancels only the render still owned by `url` and releases its content
    /// overlay. A stale callback cannot clear a newer page because both the
    /// content URL and the pending reader-mode URL are checked.
    @MainActor
    func cancelReaderModeLoad(
        for url: URL,
        readerContent: ReaderContent
    ) {
        let expectedRevision = readerModeLoadRevision &+ 1
        let ownsSelection = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        cancelReaderModeLoad(for: url)
        guard readerModeLoadRevision == expectedRevision, ownsSelection(),
              readerContent.pageURL.matchesReaderURL(url) else { return }
        readerContent.isRenderingReaderHTML = false
    }

    @MainActor
    public func markReaderModeLoadComplete(for url: URL) {
        let revision = readerModeLoadRevision
        completeReaderModeLoad(for: url) { self.readerModeLoadRevision == revision }
    }

    private func completeReaderModeLoad(for url: URL, ownsCompletion: () -> Bool) {
        guard ownsCompletion(), renderAccountIsCurrent(for: url) else { return }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let matchesPending = pendingKeysMatch(pendingReaderModeTargetURL, canonicalURL)
        let matchesLastRendered = pendingKeysMatch(lastRenderedTargetURL, canonicalURL)
        let matchesExpected = authoritativeSyntheticReaderLoaderURL.map {
            urlsMatchWithoutHashForHotfix($0, canonicalURL)
        } ?? false
        guard matchesPending || matchesLastRendered || matchesExpected else {
            return
        }
        let renderKey = canonicalRenderKey(canonicalURL)
        if completedRenderOwner?.key == renderKey, completedRenderOwner?.contentIsCurrent?() == false { return }
        let source = activeRendersByURL[renderKey]?.progressSource
            ?? (completedRenderOwner?.key == renderKey ? completedRenderOwner?.progressSource : nil)
        defer {
            if !isReaderModeLoadPending(for: canonicalURL) { source?.complete() }
        }
        if pendingReaderModeTargetURL != nil, (readabilityContent?.utf8.count ?? 0) == 0,
           handleEmptyReadabilityCompletion(url: canonicalURL, ownsCompletion: ownsCompletion) {
            return
        }
        updatePendingReaderModeURL(nil)
        guard ownsCompletion() else { return }
        _ = publishSyntheticReaderLoaderExpectation(for: nil)
        guard ownsCompletion() else { return }
        expectedSyntheticReaderNavigation = nil
        readerModeLoading(false)
        guard ownsCompletion() else { return }
        if let activeRender = activeRendersByURL[renderKey],
           completedRenderOwner?.generation != activeRender.generation {
            completedRenderOwner = CompletedRenderOwner(
                key: renderKey,
                generation: activeRender.generation,
                loadRevision: activeRender.loadRevision,
                accountSession: activeRender.accountSession,
                accountBoundaryID: activeRender.accountBoundaryID,
                progressSource: activeRender.progressSource,
                contentIsCurrent: activeRender.originatingContentIsCurrent,
                navigator: activeRender.navigator, navigationIntent: activeRender.navigationIntent
            )
        }
        updateLastRenderedURL(canonicalURL)
        if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
    }

    @MainActor
    public func isReaderModeLoadPending(for url: URL) -> Bool {
        pendingKeysMatch(pendingReaderModeURL, url)
    }

    @MainActor
    public func clearReadabilityCache(for url: URL) {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let matchesLastRendered = pendingKeysMatch(lastRenderedTargetURL, canonicalURL)
        let matchesPending = pendingKeysMatch(pendingReaderModeURL, canonicalURL)
        let isHandling = isReaderModeHandlingURL(canonicalURL)
        let shouldClear = matchesLastRendered || matchesPending || isHandling || readabilityContent != nil
        guard shouldClear else { return }
        cancelActiveRender(for: canonicalURL)
        readabilityContent = nil
        readabilityContainerSelector = nil
        readabilityContainerFrameInfo = nil
        _ = publishSyntheticReaderLoaderExpectation(for: nil)
        expectedSyntheticReaderNavigation = nil
        if matchesLastRendered { updateLastRenderedURL(nil) }
        if completedRenderOwner?.key == canonicalRenderKey(canonicalURL) {
            retireCompletedRender()
        }
        if matchesPending {
            updatePendingReaderModeURL(nil)
        }
    }

    @MainActor
    @discardableResult
    public func handleRenderedReaderDocumentReady(
        pageURL: URL,
        hasReaderContent: Bool,
        renderGeneration: UUID? = nil,
        navigator committedNavigator: WebViewNavigator? = nil,
        binding: WebViewScriptCaller.JavaScriptBindingToken? = nil,
        ownsDocument: @MainActor () -> Bool = { true }
    ) -> Bool {
        let canonicalURL = pageURL.canonicalReaderContentURLForHotfix()
        let renderKey = canonicalRenderKey(canonicalURL)
        let admittedNavigator = committedNavigator ?? navigator
        let revision = readerModeLoadRevision
        func ownsReadiness() -> Bool {
            guard ownsDocument(), readerModeLoadRevision == revision,
                  isCurrentOrCompletedRenderReady(for: canonicalURL, reportedGeneration: renderGeneration)
            else { return false }
            if let completed = completedRenderOwner, completed.key == renderKey,
               completed.generation == renderGeneration {
                guard let admittedNavigator else { return false }
                return completed.ownsNavigation(in: admittedNavigator)
            }
            if let active = activeRendersByURL[renderKey] {
                guard let renderNavigator = active.navigator, renderNavigator === admittedNavigator else {
                    return false
                }
                return renderNavigator.isCurrent(active.navigationIntent)
            }
            return true
        }
        guard hasReaderContent, !pageURL.isReaderURLLoaderURL else { return false }

        let pendingMatches = pendingKeysMatch(pendingReaderModeTargetURL, canonicalURL)
        let expectedMatches = authoritativeSyntheticReaderLoaderURL.map { urlsMatchWithoutHashForHotfix($0, pageURL) } ?? false
        let completedMatches = urlMatchesLastRendered(canonicalURL)
            || (completedRenderOwner?.key == renderKey && completedRenderOwner?.generation == renderGeneration)
        guard pendingMatches || expectedMatches || completedMatches, ownsReadiness() else { return false }
        let readiness = renderGeneration.map { ReaderDocumentReadinessID(generation: $0, binding: binding) }
        if let readiness {
            // Reattached WebViews can replay the same generated HTML with a
            // fresh document binding. That document still needs a ready signal.
            guard publishingReaderDocumentReadiness != readiness,
                  settledReaderDocumentReadiness != readiness else { return false }
            publishingReaderDocumentReadiness = readiness
        }
        defer {
            if let readiness, publishingReaderDocumentReadiness == readiness {
                publishingReaderDocumentReadiness = nil
            }
        }

        admittedNavigator?.forceClearLoadingIndicators(
            reason: "readerMode.syntheticLoad.renderReady",
            pageURL: canonicalURL
        )

        guard ownsReadiness() else { return false }
        // A new binding needs document readiness, but replaying the same
        // render must not complete the logical load or clear another app load.
        let renderAlreadySettled = readiness.map {
            settledReaderDocumentReadiness?.generation == $0.generation
        } ?? false
        if !renderAlreadySettled {
            if expectedMatches {
                publishSyntheticReaderLoaderExpectation(for: nil)
            }
            guard ownsReadiness() else { return false }
            completeReaderModeLoad(for: canonicalURL, ownsCompletion: ownsReadiness)
        }
        guard ownsReadiness() else { return false }
        if let readiness {
            settledReaderDocumentReadiness = readiness
        }
        if completedRenderOwner?.key == canonicalRenderKey(canonicalURL),
           completedRenderOwner?.generation == renderGeneration {
            completedRenderOwner?.awaitsFontFirstPaint = false
        }
        return true
    }

    private func handleEmptyReadabilityCompletion(url: URL, ownsCompletion: () -> Bool) -> Bool {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()

        if urlMatchesLastRendered(canonicalURL) {
            updatePendingReaderModeURL(nil)
            guard ownsCompletion() else { return true }
            readerModeLoading(false)
            if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
            return true
        }

        if canonicalURL.isSnippetURL {
            updatePendingReaderModeURL(nil)
            guard ownsCompletion() else { return true }
            publishSyntheticReaderLoaderExpectation(for: nil)
            guard ownsCompletion() else { return true }
            lastFallbackLoaderURL = canonicalURL
            readerModeLoading(false)
            if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
            return true
        }

        if authoritativeSyntheticReaderLoaderURL != nil {
            return true
        }

        updatePendingReaderModeURL(nil)
        guard ownsCompletion() else { return true }
        lastFallbackLoaderURL = canonicalURL
        readerModeLoading(false)
        if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
        return true
    }

    func isReaderModeHandlingURL(_ url: URL) -> Bool {
        if let pendingReaderModeURL, pendingKeysMatch(pendingReaderModeURL, url) {
            return true
        }
        if let lastRenderedTargetURL, pendingKeysMatch(lastRenderedTargetURL, url) {
            return true
        }
        if hasActiveRender(for: url) {
            return true
        }
        return false
    }

    func resolveSharedReaderFontCSSBase64() async -> String? {
        if let sharedFontCSSBase64, !sharedFontCSSBase64.isEmpty {
            return sharedFontCSSBase64
        }
        if let sharedFontCSSBase64Provider {
            let base64 = await sharedFontCSSBase64Provider()
            guard let base64, !base64.isEmpty else {
                return nil
            }
            return base64
        }
        return nil
    }

    private func shouldUseDeferredSharedReaderFontGate(for pageURL: URL) async -> Bool {
        if sharedReaderFontUsesLocalScheme(for: pageURL) {
            return true
        }
        return false
    }

    private func managedFirstPaintFontFamily(for pageURL: URL) -> String? {
        let family = readerFontFamilyName
        guard let scheme = pageURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let asset = sharedReaderFontAsset, asset.enablesRuntimeResourceDelivery,
              asset.supportsFamily(family), asset.systemFontNames[family] != nil,
              sharedFontCSSBase64Provider != nil || sharedFontCSSBase64?.isEmpty == false else {
            return nil
        }
        return family
    }

    private func evaluateReaderDocumentJavaScript(
        _ js: String,
        arguments: [String: any Sendable]? = nil,
        duplicateInMultiTargetFrames: Bool = false,
        scriptCaller: WebViewScriptCaller,
        requiring bindingToken: WebViewScriptCaller.JavaScriptBindingToken?
    ) async throws -> Any? {
        if let bindingToken {
            return try await scriptCaller.evaluateJavaScript(
                js,
                arguments: arguments,
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                requiring: bindingToken
            )
        }
        guard !scriptCaller.canEvaluateJavaScript else {
            throw CancellationError()
        }
        return try await scriptCaller.evaluateJavaScript(
            js,
            arguments: arguments,
            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
        )
    }

    private func ownsReaderDocumentBinding(
        _ bindingToken: WebViewScriptCaller.JavaScriptBindingToken?,
        scriptCaller: WebViewScriptCaller
    ) -> Bool {
        guard let bindingToken else {
            // An unmounted caller has no successor document to protect. A
            // mounted caller that cannot provide exact document identity must
            // fail closed instead of allowing resumed work to adopt it.
            return !scriptCaller.canEvaluateJavaScript
        }
        return scriptCaller.currentJavaScriptBindingToken == bindingToken
    }

    private struct ManagedFontRequest: Equatable {
        let binding: WebViewScriptCaller.JavaScriptBindingToken
        let revision: UInt64
        let asset: SharedReaderFontAsset
        var sequence: UInt64 = 0
    }

    private var managedFontDocumentBinding: WebViewScriptCaller.JavaScriptBindingToken?
    private var managedFontRequest: ManagedFontRequest?
    private static var managedFontRequestSequence: UInt64 = 0

    /// The request sequence fences JavaScript evaluations that finish after a
    /// newer asset request with the same font-availability revision.
    static let managedFontInstallOrderGuard = """
        if (prior?.root === root && BigInt(prior.requestSequence ?? '0') >= BigInt(fontRequestSequence)) return false;
        """

    static let managedFontFirstPaintReleaseCondition = """
        ownsStyle()
            && root.dataset.mnbFontFirstPaint === 'pending'
            && faces.some(face => face.status === 'loaded')
        """

    func bindManagedFontsToPreparedReaderDocument(
        pageURL: URL, scriptCaller: WebViewScriptCaller, navigator: WebViewNavigator
    ) {
        let binding: WebViewScriptCaller.JavaScriptBindingToken?
        if isIssuedPreparedReaderDocument(for: pageURL, navigator: navigator) {
            binding = scriptCaller.currentJavaScriptBindingToken
        } else {
            binding = nil
        }
        if managedFontDocumentBinding != binding {
            managedFontDocumentBinding = binding
            managedFontRequest = nil
        }
    }

    public func refreshManagedFontsInSyntheticReaderDocument(
        scriptCaller: WebViewScriptCaller, pageURL: URL,
        requiring binding: WebViewScriptCaller.JavaScriptBindingToken
    ) async {
        guard binding == managedFontDocumentBinding,
              scriptCaller.currentJavaScriptBindingToken == binding else { return }
        await injectSharedFontIfNeeded(scriptCaller: scriptCaller, pageURL: pageURL, requiring: binding)
    }

    private func refreshEmbeddedManagedFonts(
        _ requested: ManagedFontRequest,
        scriptCaller: WebViewScriptCaller,
        accountIsCurrent: @MainActor () -> Bool
    ) async {
        if let current = managedFontRequest,
           current.binding == requested.binding,
           current.revision == requested.revision,
           current.asset == requested.asset {
            return
        }
        Self.managedFontRequestSequence &+= 1
        var request = requested
        request.sequence = Self.managedFontRequestSequence
        managedFontRequest = request
        var installed = false
        defer {
            if !installed, managedFontRequest == request { managedFontRequest = nil }
        }
        let revision = String(request.revision)
        let styleURL = sharedReaderFontStylesheetURL(
            for: URL(string: "internal://local/")!, familyName: request.asset.horizontalFamilyName
        )
        guard var components = styleURL.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else { return }
        components.queryItems = (components.queryItems ?? []) + [.init(name: "revision", value: revision)]
        guard let sourceURL = components.url else { return }
        let asset = request.asset
        let resources = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled,
                  let response = sharedReaderFontResponse(for: sourceURL, asset: asset),
                  let css = String(data: response.data, encoding: .utf8),
                  !css.isEmpty else { return nil as (String, [[String: any Sendable]])? }
            let fonts = sharedReaderFontDocumentResources(asset: asset, sourceURL: sourceURL).map {
                ["base64": $0.base64, "mimeType": $0.mimeType, "sourceURLs": $0.sourceURLs] as [String: any Sendable]
            }
            return (css, fonts)
        }
        guard let (css, fonts) = await withTaskCancellationHandler(operation: {
            await resources.value
        }, onCancel: { resources.cancel() }),
              !Task.isCancelled, accountIsCurrent(),
              managedFontRequest == request,
              managedFontDocumentBinding == request.binding,
              sharedReaderFontAsset == request.asset,
              readerFontAvailabilityRevisionProvider() == request.revision else { return }

        let fontValues = readerFontCSSValues(horizontalFamily: readerFontFamilyName)
        let routedFamilies = Dictionary(uniqueKeysWithValues: asset.supportedFamilyNames.map {
            ($0, asset.cssFontFaceFamilyName(for: $0))
        })
        installed = (try? await evaluateReaderDocumentJavaScript(
            """
            const root = document.documentElement;
            if (!root) return false;
            const prior = globalThis.manabiReaderEmbeddedFontResources;
            \(Self.managedFontInstallOrderGuard)
            const urls = [];
            let css = stylesheet;
            try {
                for (const font of fonts) {
                    const bytes = Uint8Array.from(atob(font.base64), byte => byte.charCodeAt(0));
                    const url = URL.createObjectURL(new Blob([bytes], { type: font.mimeType }));
                    urls.push(url);
                    for (const source of font.sourceURLs) {
                        const fragment = source.indexOf('#');
                        css = css.replaceAll(source, fragment < 0 ? url : url + source.slice(fragment));
                    }
                }
                const href = URL.createObjectURL(new Blob([css], { type: 'text/css' }));
                urls.push(href);
                const previousStyle = document.getElementById('mnb-custom-fonts-inline');
                const previousLegacyBlob = globalThis.manabiReaderFontCSSBlobURL;
                const style = document.createElement('link');
                style.id = 'mnb-custom-fonts-inline';
                style.rel = 'stylesheet';
                style.href = href;
                style.dataset.mnbFontSource = 'managed-blob';
                style.dataset.mnbFontRevision = fontRevision;
                const installation = { root, revision: fontRevision, requestSequence: fontRequestSequence, urls };
                const ownsStyle = () => globalThis.manabiReaderEmbeddedFontResources === installation
                    && document.documentElement === root && style.isConnected;
                style.addEventListener('load', async () => {
                    if (!ownsStyle()) return;
                    const family = routedFamilies[root.dataset.mnbInjectedFontFamily];
                    let faces = [];
                    if (family && document.fonts?.load) {
                        try { faces = await document.fonts.load('1em ' + JSON.stringify(family), '日本語'); } catch (_) {}
                    }
                    if (!ownsStyle()) return;
                    if (\(Self.managedFontFirstPaintReleaseCondition)) {
                        (\(releaseReaderFontFirstPaintJavaScript))(root);
                    }
                    try { globalThis.manabiInvalidateVisiblePageSegmentSnapshot?.('managed-font-refresh'); } catch (_) {}
                    window.dispatchEvent(new Event('resize'));
                }, { once: true });
                const setFamily = family => {
                    const selected = family || horizontalFamily;
                    style.dataset.mnbInjectedFontFamily = selected;
                    root.dataset.mnbInjectedFontFamily = selected;
                    return style;
                };
                globalThis.manabiHorizontalFontFamilyName = horizontalFamily;
                globalThis.manabiVerticalFontFamilyName = verticalFamily;
                root.dataset.mnbHorizontalFontFamily = horizontalFamily;
                root.dataset.mnbVerticalFontFamily = verticalFamily;
                for (const element of [root, document.body]) {
                    element?.style.setProperty('--mnb-content-font', horizontalCSS);
                    element?.style.setProperty('--mnb-content-vertical-font', verticalCSS);
                }
                setFamily(document.body?.dataset.mnbWritingDirection === 'vertical'
                    ? verticalFamily : horizontalFamily);
                if (previousStyle) previousStyle.replaceWith(style);
                else (document.head || root).appendChild(style);
                globalThis.manabiReaderEmbeddedFontResources = installation;
                globalThis.manabiReaderFontCSSBlobURL = href;
                globalThis.manabiReaderFontCSSText = css;
                globalThis.manabiReaderFontInjectionMode = 'managed-blob';
                globalThis.manabiEnsureReaderFontStyle = setFamily;
                root.dataset.mnbFontInjected = '1';
                for (const previousURL of prior?.urls ?? []) URL.revokeObjectURL(previousURL);
                if (!prior && previousStyle?.href === previousLegacyBlob && previousLegacyBlob) {
                    URL.revokeObjectURL(previousLegacyBlob);
                }
                try { globalThis.manabiApplyDirectionalInjectedFont?.(); } catch (_) {}
                return true;
            } catch (_) {
                for (const url of urls) URL.revokeObjectURL(url);
                return false;
            }
            """,
            arguments: [
                "stylesheet": css, "fonts": fonts, "fontRevision": revision,
                "fontRequestSequence": String(request.sequence),
                "horizontalFamily": fontValues.horizontalFamily, "verticalFamily": fontValues.verticalFamily,
                "routedFamilies": routedFamilies,
                "horizontalCSS": asset.cssFontFamilyList(for: fontValues.horizontalFamily),
                "verticalCSS": asset.cssFontFamilyList(for: fontValues.verticalFamily),
            ],
            scriptCaller: scriptCaller,
            requiring: request.binding
        )) as? Bool == true
    }

    func injectSharedFontIfNeeded(
        scriptCaller: WebViewScriptCaller,
        pageURL: URL,
        requiring bindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil
    ) async {
        let bindingToken = bindingToken ?? scriptCaller.currentJavaScriptBindingToken
        let accountSession = readerAccountSessionAccess?.snapshot
        let accountBoundaryID = readerAccountSessionAccess?.boundaryID
        let accountIsCurrent = { @MainActor in
            self.readerAccountSessionAccess?.snapshot == accountSession
                && self.readerAccountSessionAccess?.boundaryID == accountBoundaryID
                && self.renderAccountIsCurrent(for: pageURL)
        }
        guard accountIsCurrent(), pageURL.absoluteString != "about:blank" else {
            return
        }
        let fontValues = readerFontCSSValues(horizontalFamily: readerFontFamilyName)
        if let stylesheetURLTemplate = sharedReaderFontStylesheetURLTemplate(for: pageURL) {
            let routedFontFamilies = sharedReaderFontAsset.map { asset in
                Dictionary(uniqueKeysWithValues: asset.supportedFamilyNames.compactMap { family -> (String, String)? in
                    let routedFamily = asset.cssFontFaceFamilyName(for: family)
                    return routedFamily == family ? nil : (family, routedFamily)
                })
            } ?? [:]
            let js = """
            (function() {
                const postLog = (_message) => {};
                const setFontPendingState = (pending) => {
                    const root = document.documentElement;
                    if (!root) return;
                    if (pending) {
                        if (root.dataset.mnbFontReady === '1') return;
                        root.dataset.mnbFontPending = '1';
                        root.dataset.mnbFontReady = '0';
                    } else {
                        delete root.dataset.mnbFontPending;
                        root.dataset.mnbFontReady = '1';
                    }
                    postLog('pending=' + (pending ? '1' : '0')
                        + ' mode=local-scheme'
                        + ' href=' + window.location.href
                        + ' fontsStatus=' + (document.fonts?.status || 'nil'));
                };
                const resolveInitialStylesheetURL = (desiredFamily) => {
                    const family = desiredFamily || 'YuKyokasho';
                    return stylesheetURLTemplate.replace('__MANABI_FONT_FAMILY__', encodeURIComponent(family))
                        + '&revision=' + encodeURIComponent(fontRevision);
                };
                const ensureReaderFontStyle = (desiredFamily) => {
                    const root = document.documentElement;
                    if (!root) return null;
                    const family = desiredFamily
                        || root?.dataset?.mnbHorizontalFontFamily
                        || globalThis.manabiHorizontalFontFamilyName
                        || 'YuKyokasho';
                    const stylesheetURL = resolveInitialStylesheetURL(family);
                    let style = document.getElementById('mnb-custom-fonts-inline');
                    if (!style) {
                        style = document.createElement('link');
                        style.id = 'mnb-custom-fonts-inline';
                        style.rel = 'stylesheet';
                        (document.head || document.documentElement).appendChild(style);
                    }
                    if (style.href !== stylesheetURL) style.href = stylesheetURL;
                    style.dataset.mnbInjectedFontFamily = family;
                    style.dataset.mnbFontSource = 'local-scheme';
                    root.dataset.mnbInjectedFontFamily = family;
                    root.dataset.mnbFontInjected = '1';
                    style.onload = () => postLog('stylesheetLoaded mode=local-scheme family=' + family + ' href=' + window.location.href);
                    style.onerror = () => {
                        postLog('stylesheetError mode=local-scheme family=' + family + ' href=' + window.location.href);
                        setFontPendingState(false);
                    };
                    postLog('stylesheetPrepared mode=local-scheme family=' + family + ' href=' + window.location.href);
                    return style;
                };
                globalThis.manabiReaderFontInjectionMode = 'local-scheme';
                globalThis.manabiEnsureReaderFontStyle = ensureReaderFontStyle;
                let gateTimeout = null;
                const scheduleGateTimeout = () => {
                    if (gateTimeout) {
                        clearTimeout(gateTimeout);
                    }
                    gateTimeout = setTimeout(() => {
                        postLog('timeoutClear mode=local-scheme href=' + window.location.href);
                        setFontPendingState(false);
                    }, 4000);
                };
                const waitForFontReady = async (desiredFamily, style) => {
                    const fontSet = document.fonts;
                    if (!fontSet) return;
                    if (desiredFamily && typeof fontSet.load === 'function') {
                        try {
                            const routedFamily = style?.tagName === 'LINK' ? routedFontFamilies[desiredFamily] : null
                            if (routedFamily) {
                                await fontSet.load('1em ' + JSON.stringify(routedFamily), '日本語')
                            } else {
                                await fontSet.load("1em '" + desiredFamily + "'")
                            }
                        } catch (_) {}
                    }
                    if (typeof fontSet.ready === 'object' && fontSet.ready && typeof fontSet.ready.then === 'function') {
                        try {
                            await fontSet.ready;
                        } catch (_) {}
                    }
                };
                return (async () => {
                    const root = document.documentElement;
                    const horizontalFamily =
                        typeof horizontalFontFamily !== 'undefined'
                        ? horizontalFontFamily
                        : arguments?.horizontalFontFamily;
                    const verticalFamily =
                        typeof verticalFontFamily !== 'undefined'
                        ? verticalFontFamily
                        : arguments?.verticalFontFamily;
                    if (horizontalFamily) {
                        globalThis.manabiHorizontalFontFamilyName = horizontalFamily;
                        root.dataset.mnbHorizontalFontFamily = horizontalFamily;
                    }
                    if (verticalFamily) {
                        globalThis.manabiVerticalFontFamilyName = verticalFamily;
                        root.dataset.mnbVerticalFontFamily = verticalFamily;
                    }
                    const writingDirection =
                        document.body?.dataset?.mnbWritingDirection
                        || root.dataset.mnbWritingDirection
                        || null;
                    const desiredFamily =
                        writingDirection === 'vertical'
                        ? (root.dataset.mnbVerticalFontFamily || verticalFamily)
                        : (root.dataset.mnbHorizontalFontFamily
                        || globalThis.manabiHorizontalFontFamilyName
                        || 'YuKyokasho');
                    setFontPendingState(true);
                    scheduleGateTimeout();
                    const style = ensureReaderFontStyle(desiredFamily)
                    try { globalThis.manabiForwardReaderFontToEbookDocuments?.('readerMode-local-scheme-inject'); } catch (_) {}
                    try { window.parent?.manabiForwardReaderFontToEbookDocuments?.('readerMode-local-scheme-inject-child'); } catch (_) {}
                    if (typeof window.manabiApplyDirectionalInjectedFont === 'function') {
                        window.manabiApplyDirectionalInjectedFont();
                    }
                    const resolvedFamily =
                        document.documentElement?.dataset?.mnbInjectedFontFamily
                        || desiredFamily
                        || null;
                    await waitForFontReady(resolvedFamily, style)
                    if (gateTimeout) {
                        clearTimeout(gateTimeout);
                        gateTimeout = null;
                    }
                    postLog('fontsReady mode=local-scheme family=' + (resolvedFamily || 'nil') + ' href=' + window.location.href);
                    setFontPendingState(false);
                })().catch((e) => {
                    if (gateTimeout) {
                        clearTimeout(gateTimeout);
                        gateTimeout = null;
                    }
                    postLog('error mode=local-scheme href=' + window.location.href + ' error=' + String(e));
                    setFontPendingState(false);
                });
            })();
            """
            guard accountIsCurrent() else { return }
            _ = try? await evaluateReaderDocumentJavaScript(
                js,
                arguments: [
                    "stylesheetURLTemplate": stylesheetURLTemplate,
                    "horizontalFontFamily": fontValues.horizontalFamily,
                    "verticalFontFamily": fontValues.verticalFamily,
                    "routedFontFamilies": routedFontFamilies,
                    "fontRevision": String(readerFontAvailabilityRevisionProvider()),
                ],
                duplicateInMultiTargetFrames: true,
                scriptCaller: scriptCaller,
                requiring: bindingToken
            )
            return
        }

        guard !pageURL.isReaderURLLoaderURL else {
            return
        }
        if let bindingToken, bindingToken == managedFontDocumentBinding,
           ["http", "https"].contains(pageURL.scheme?.lowercased() ?? ""),
           let asset = sharedReaderFontAsset, asset.enablesRuntimeResourceDelivery {
            await refreshEmbeddedManagedFonts(
                .init(binding: bindingToken, revision: readerFontAvailabilityRevisionProvider(), asset: asset),
                scriptCaller: scriptCaller, accountIsCurrent: accountIsCurrent
            )
            return
        }
        guard let blobPayload = readerModeSharedFontBlobPayloadCache.payload(
            base64CSS: await resolveSharedReaderFontCSSBase64()
        ) else {
            return
        }
        let fontHash = blobPayload.identity
        let blobFontValues = readerFontCSSValues(horizontalFamily: readerFontFamilyName)
        let js = """
            (function() {
                const root = document.documentElement
                if (!root) return
                const postLog = (_message) => {};
                const isLoaderShellDocument = () => {
                    const href = window.location.href || '';
                    return href.startsWith('internal://local/load/reader');
                };
                const setFontPendingState = (pending) => {
                    if (root !== document.documentElement || root.dataset.mnbFontFirstPaint !== undefined) return
                if (pending) {
                    root.dataset.mnbFontPending = '1';
                    root.dataset.mnbFontReady = '0';
                } else {
                    delete root.dataset.mnbFontPending;
                    root.dataset.mnbFontReady = '1';
                }
                postLog('pending=' + (pending ? '1' : '0')
                    + ' mode=blob'
                    + ' href=' + window.location.href
                    + ' fontsStatus=' + (document.fonts?.status || 'nil'));
            };
            const replaceFontBlob = (css, fontHash, desiredFamily) => {
                if (!css) return null;
                const resolvedCSS = css;
                const blob = new Blob([resolvedCSS], { type: 'text/css' });
                const nextBlobURL = URL.createObjectURL(blob);
                const previousBlobURL = globalThis.manabiReaderFontCSSBlobURL || null;
                globalThis.manabiReaderFontCSSBlobURL = nextBlobURL;
                globalThis.manabiReaderFontCSSHash = fontHash;
                globalThis.manabiReaderFontInjectionMode = 'blob';
                if (previousBlobURL && previousBlobURL !== nextBlobURL) {
                    try { URL.revokeObjectURL(previousBlobURL); } catch (_) {}
                }
                return nextBlobURL;
                };
                const ensureReaderFontStyle = (desiredFamily) => {
                    if (isLoaderShellDocument()) {
                        postLog('skipLoaderShell mode=blob href=' + window.location.href);
                        return null;
                    }
                    const root = document.documentElement;
                    if (!root) return null;
                let style = document.getElementById('mnb-custom-fonts-inline');
                if (style) return style;
                const css = globalThis.manabiReaderFontCSSText || '';
                if (!css) return null;
                const blobURL = replaceFontBlob(css, fontHash, desiredFamily);
                if (!blobURL) return null;
                style = document.createElement('link');
                style.id = 'mnb-custom-fonts-inline';
                style.rel = 'stylesheet';
                style.href = blobURL;
                style.dataset.mnbFontHash = fontHash;
                if (desiredFamily) {
                    style.dataset.mnbInjectedFontFamily = desiredFamily;
                }
                style.onload = () => postLog('stylesheetLoaded mode=blob family=' + (desiredFamily || 'nil') + ' href=' + window.location.href);
                style.onerror = () => {
                    postLog('stylesheetError mode=blob family=' + (desiredFamily || 'nil') + ' href=' + window.location.href);
                    setFontPendingState(false);
                };
                (document.head || document.documentElement).appendChild(style);
                postLog('stylesheetPrepared mode=blob family=' + (desiredFamily || 'nil') + ' href=' + window.location.href);
                return style;
                };
                if (isLoaderShellDocument()) {
                    postLog('skipLoaderShell mode=blob href=' + window.location.href);
                    return;
                }
                globalThis.manabiEnsureReaderFontStyle = ensureReaderFontStyle;
                let gateTimeout = null;
            const scheduleGateTimeout = () => {
                if (gateTimeout) {
                    clearTimeout(gateTimeout);
                }
                gateTimeout = setTimeout(() => {
                    postLog('timeoutClear mode=blob href=' + window.location.href);
                    setFontPendingState(false);
                }, 4000);
            };
            const waitForFontReady = async (desiredFamily) => {
                const fontSet = document.fonts;
                if (!fontSet) return;
                if (desiredFamily && typeof fontSet.load === 'function') {
                    try {
                        await fontSet.load("1em '" + desiredFamily + "'");
                    } catch (_) {}
                }
                if (typeof fontSet.ready === 'object' && fontSet.ready && typeof fontSet.ready.then === 'function') {
                    try {
                        await fontSet.ready;
                    } catch (_) {}
                }
            };
            const currentSelectedFamily = () => {
                const direction = document.body?.dataset.mnbWritingDirection || root.dataset.mnbWritingDirection
                return direction === 'vertical' ? root.dataset.mnbVerticalFontFamily : root.dataset.mnbHorizontalFontFamily
            }
            const revealOnSelectedFont = async (style) => {
                if (root.dataset.mnbFontFirstPaint !== 'pending') return
                const family = currentSelectedFamily()
                const ownsFirstPaint = () =>
                    root === document.documentElement
                    && root.dataset.mnbFontFirstPaint === 'pending'
                    && style === document.getElementById('mnb-custom-fonts-inline')
                    && family === currentSelectedFamily()
                const settledEvent = 'manabi-reader-font-first-paint-settled'
                let finishFirstPaint
                const firstPaintSettled = new Promise(resolve => {
                    finishFirstPaint = () => resolve(false)
                    root.addEventListener(settledEvent, finishFirstPaint)
                })
                let finishStylesheet
                let failStylesheet
                const selectedFontIsReady = async () => {
                    if (!style || !family || !ownsFirstPaint() || typeof document.fonts?.load !== 'function') return false
                    if (style.tagName === 'LINK' && !style.sheet) {
                        const stylesheetLoaded = await new Promise(resolve => {
                            finishStylesheet = () => resolve(true)
                            failStylesheet = () => resolve(false)
                            style.addEventListener('load', finishStylesheet, { once: true })
                            style.addEventListener('error', failStylesheet, { once: true })
                        })
                        if (!stylesheetLoaded) return false
                    }
                    if (!ownsFirstPaint()) return false
                    const faces = await document.fonts.load("1em '" + family + "'", '日本語')
                    return faces.some(face => face.status === 'loaded')
                }
                try {
                    if (await Promise.race([selectedFontIsReady(), firstPaintSettled]) && ownsFirstPaint()) {
                        (\(releaseReaderFontFirstPaintJavaScript))(root)
                    }
                } finally {
                    root.removeEventListener(settledEvent, finishFirstPaint)
                    if (finishStylesheet) style.removeEventListener('load', finishStylesheet)
                    if (failStylesheet) style.removeEventListener('error', failStylesheet)
                    failStylesheet?.()
                }
            }
            return (async () => {
                const horizontalFamily =
                    typeof horizontalFontFamily !== 'undefined'
                    ? horizontalFontFamily
                    : arguments?.horizontalFontFamily;
                const verticalFamily =
                    typeof verticalFontFamily !== 'undefined'
                    ? verticalFontFamily
                    : arguments?.verticalFontFamily;
                if (horizontalFamily) {
                    globalThis.manabiHorizontalFontFamilyName = horizontalFamily;
                    root.dataset.mnbHorizontalFontFamily = horizontalFamily;
                }
                if (verticalFamily) {
                    globalThis.manabiVerticalFontFamilyName = verticalFamily;
                    root.dataset.mnbVerticalFontFamily = verticalFamily;
                }
                const writingDirection =
                    document.body?.dataset?.mnbWritingDirection
                    || root.dataset.mnbWritingDirection
                    || null;
                const desiredFamily =
                    writingDirection === 'vertical'
                    ? (root.dataset.mnbVerticalFontFamily || verticalFamily)
                    : (root.dataset.mnbHorizontalFontFamily
                    || globalThis.manabiHorizontalFontFamilyName
                    || null);
                setFontPendingState(true);
                if (root.dataset.mnbFontFirstPaint === undefined) scheduleGateTimeout()
                let style = ensureReaderFontStyle(desiredFamily);
                if (!style) {
                    const css = atob(fontCSSBase64);
                    globalThis.manabiReaderFontCSSText = css;
                    const blobURL = replaceFontBlob(css, fontHash, desiredFamily);
                    style = document.createElement('link');
                    style.id = 'mnb-custom-fonts-inline';
                    style.rel = 'stylesheet';
                    style.href = blobURL;
                    style.dataset.mnbFontHash = fontHash;
                    if (desiredFamily) {
                        style.dataset.mnbInjectedFontFamily = desiredFamily;
                    }
                    (document.head || document.documentElement).appendChild(style);
                    root.dataset.mnbFontInjected = '1';
                }
                if (typeof window.manabiApplyDirectionalInjectedFont === 'function') {
                    window.manabiApplyDirectionalInjectedFont();
                }
                try { globalThis.manabiForwardReaderFontToEbookDocuments?.('readerMode-blob-inject'); } catch (_) {}
                try { window.parent?.manabiForwardReaderFontToEbookDocuments?.('readerMode-blob-inject-child'); } catch (_) {}
                const resolvedFamily =
                    document.documentElement?.dataset?.mnbInjectedFontFamily
                    || desiredFamily
                    || null;
                if (root.dataset.mnbFontFirstPaint !== undefined) {
                    await revealOnSelectedFont(style)
                    return
                }
                await waitForFontReady(resolvedFamily);
                if (gateTimeout) {
                    clearTimeout(gateTimeout);
                    gateTimeout = null;
                }
                postLog('fontsReady mode=blob family=' + (resolvedFamily || 'nil') + ' href=' + window.location.href);
                setFontPendingState(false);
            })().catch((e) => {
                if (gateTimeout) {
                    clearTimeout(gateTimeout);
                    gateTimeout = null;
                }
                postLog('error mode=blob href=' + window.location.href + ' error=' + String(e));
                setFontPendingState(false);
            });
        })();
        """
        guard accountIsCurrent() else { return }
        _ = try? await evaluateReaderDocumentJavaScript(
            js,
            arguments: [
                "fontCSSBase64": blobPayload.base64CSS,
                "fontHash": fontHash,
                "horizontalFontFamily": blobFontValues.horizontalFamily,
                "verticalFontFamily": blobFontValues.verticalFamily,
            ],
            duplicateInMultiTargetFrames: true,
            scriptCaller: scriptCaller,
            requiring: bindingToken
        )
    }
    
    public func isReaderModeVisibleInMenu(content: any ReaderContentProtocol) -> Bool {
        return !isReaderMode && content.isReaderModeOfferHidden && content.isReaderModeAvailable && !content.isReaderModeByDefault
    }
    
    public init() { }

    private struct PreparedReaderNavigation {
        weak var navigator: WebViewNavigator?
        let intent: WebViewNavigator.IssuedDataNavigationIdentity
        let url: URL
        var urlTransitionIntentID: UUID?
    }
    private var expectedSyntheticReaderNavigation: PreparedReaderNavigation?

    func isIssuedPreparedReaderDocument(for url: URL, navigator: WebViewNavigator) -> Bool {
        guard let dispatched = expectedSyntheticReaderNavigation else { return false }
        return dispatched.navigator === navigator
            && navigator.isCurrent(dispatched.intent)
            && urlsMatchWithoutHashForHotfix(dispatched.url, url)
    }

    private func preparedReaderNavigationIsCurrent() -> Bool {
        guard let dispatched = expectedSyntheticReaderNavigation else { return false }
        guard dispatched.navigator?.isCurrent(dispatched.intent) == true else {
            expectedSyntheticReaderNavigation = nil
            _ = publishSyntheticReaderLoaderExpectation(for: nil)
            return false
        }
        return true
    }

    func expectSyntheticReaderLoaderCommit(for baseURL: URL?) {
        expectedSyntheticReaderNavigation = nil
        _ = publishSyntheticReaderLoaderExpectation(for: baseURL)
    }

    @discardableResult
    private func publishSyntheticReaderLoaderExpectation(for baseURL: URL?) -> UUID {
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

    private func clearSyntheticReaderLoaderExpectation(ifOwnedBy receipt: UUID) {
        guard syntheticReaderLoaderExpectation.receipt == receipt else { return }
        publishSyntheticReaderLoaderExpectation(for: nil)
    }

    func expectsSyntheticReaderLoaderCommit(for url: URL) -> Bool {
        guard let expectedSyntheticReaderLoaderURL = authoritativeSyntheticReaderLoaderURL else { return false }
        // An explicit navigation, including a same-URL user reload, supersedes
        // this prepared document. Its URL callback must acquire normal ownership.
        if expectedSyntheticReaderNavigation != nil, !preparedReaderNavigationIsCurrent() {
            return false
        }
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
                _ = publishSyntheticReaderLoaderExpectation(for: nil)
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
    private func consumeSyntheticReaderLoaderExpectationIfNeeded(for url: URL) -> Bool {
        if expectsSyntheticReaderLoaderCommit(for: url) {
            _ = publishSyntheticReaderLoaderExpectation(for: nil)
            return true
        }
        return false
    }

    private func updateLastRenderedURL(_ newValue: URL?) {
        lastRenderedTargetURL = newValue
        // A willSet subscriber can start another load and invalidate this render
        // before the published value is stored. Publish the latest target.
        guard !isPublishingLastRenderedURL else { return }
        isPublishingLastRenderedURL = true
        defer { isPublishingLastRenderedURL = false }
        while lastRenderedURL != lastRenderedTargetURL {
            lastRenderedURL = lastRenderedTargetURL
        }
    }

    private func updatePendingReaderModeURL(_ newValue: URL?) {
        if let newValue, newValue.absoluteString == "about:blank" {
            return
        }
        pendingReaderModeTargetURL = newValue?.canonicalReaderContentURLForHotfix()
        // Publish the newest pending intent if a willSet subscriber starts
        // another load while this update is being delivered.
        guard !isPublishingPendingReaderModeURL else { return }
        isPublishingPendingReaderModeURL = true
        defer { isPublishingPendingReaderModeURL = false }
        while pendingReaderModeURL != pendingReaderModeTargetURL {
            pendingReaderModeURL = pendingReaderModeTargetURL
        }
    }

    private func normalizedPendingMatchKey(for url: URL?) -> String? {
        guard let url else { return nil }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        if let snippetKey = canonicalURL.snippetKey {
            return "snippet:\(snippetKey)"
        }
        return canonicalURL.removingFragmentIfNeeded().absoluteString
    }

    private func pendingKeysMatch(_ lhs: URL?, _ rhs: URL?) -> Bool {
        normalizedPendingMatchKey(for: lhs) == normalizedPendingMatchKey(for: rhs)
    }

    private func canonicalRenderKey(_ url: URL) -> String {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        return normalizedPendingMatchKey(for: canonicalURL) ?? canonicalURL.absoluteString
    }

    @MainActor
    public func currentRenderGenerationDescription(for url: URL) -> String {
        renderGenerationDescription(for: canonicalRenderKey(url))
    }

    private func renderGenerationDescription(for key: String) -> String {
        if let activeGeneration = activeRendersByURL[key]?.generation {
            return activeGeneration.uuidString
        }
        if completedRenderOwner?.key == key {
            return completedRenderOwner?.generation.uuidString ?? "nil"
        }
        return "nil"
    }

    private func isCurrentOrCompletedRenderReady(
        for url: URL,
        reportedGeneration: UUID?
    ) -> Bool {
        let key = canonicalRenderKey(url)
        guard renderAccountIsCurrent(for: url) else { return false }
        let active = activeRendersByURL[key]
        let activeGeneration = active.flatMap {
            $0.loadRevision == readerModeLoadRevision && !$0.hasDispatchedHTML && !$0.task.isCancelled && $0.originatingContentIsCurrent()
                && $0.progressSource?.canContinue != false ? $0.generation : nil
        }
        let hasCompletedOwner = completedRenderOwner?.key == key
        let completedGeneration = hasCompletedOwner && completedRenderOwner?.loadRevision == readerModeLoadRevision
            && completedRenderOwner?.contentIsCurrent?() != false ? completedRenderOwner?.generation : nil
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

    private func renderAccountIsCurrent(for url: URL) -> Bool {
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

    private func urlMatchesLastRendered(_ url: URL) -> Bool {
        guard let lastRenderedTargetURL else { return false }
        return pendingKeysMatch(lastRenderedTargetURL, url)
    }

    private func hasActiveRender(for url: URL) -> Bool {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key] else {
            return false
        }
        guard render.loadRevision == readerModeLoadRevision, !render.task.isCancelled, render.originatingContentIsCurrent(),
              render.hasDispatchedHTML || render.progressSource?.canContinue != false else {
            retireRender(forKey: key, ifOwnedBy: render.generation)
            return false
        }
        return true
    }

    private func ownsRender(for url: URL, generation: UUID) -> Bool {
        guard let render = activeRendersByURL[canonicalRenderKey(url)] else { return false }
        return render.generation == generation && render.loadRevision == readerModeLoadRevision
    }

    private func retireCompletedRender() {
        let source = completedRenderOwner?.progressSource
        completedRenderOwner = nil
        source?.retire()
    }

    private func retireRender(forKey key: String, ifOwnedBy generation: UUID? = nil) {
        if let generation, activeRendersByURL[key]?.generation != generation { return }
        let retired = activeRendersByURL.removeValue(forKey: key)
        if let retired, completedRenderOwner?.generation == retired.generation {
            completedRenderOwner = nil
        }
        retired?.task.cancel()
        retired?.progressSource?.retire()
    }

    private func ownsPreparationNavigation(for url: URL, generation: UUID) -> Bool {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key], render.generation == generation,
              render.loadRevision == readerModeLoadRevision, let navigator = render.navigator else { return false }
        return navigator.isCurrent(render.navigationIntent)
    }

    /// A prepared data load takes over from its loader only after the navigator
    /// accepts it. Synchronous progress observers may issue another load.
    private func dispatchPreparedHTML(
        _ data: Data, baseURL: URL, for url: URL, generation: UUID,
        navigator: WebViewNavigator, readerContent: ReaderContent, content: any ReaderContentProtocol,
        awaitsFontFirstPaint: Bool = false
    ) -> Bool {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key],
              ownsPreparationNavigation(for: url, generation: generation),
              isCurrentRender(for: url, generation: generation) else { return false }
        let issued = navigator.loadPreparedData(
            data, mimeType: "text/html", characterEncodingName: "UTF-8", baseURL: baseURL,
            progressSourceID: render.progressSource?.id
        )
        guard let issued, navigator.isCurrent(issued),
              ownsRender(for: url, generation: generation),
              !render.task.isCancelled, render.originatingContentIsCurrent() else {
            if navigator.issuedNavigationIdentity != nil {
                // A newer navigation won during publication. Its loading state is private to it.
                retireRender(forKey: key, ifOwnedBy: generation)
            }
            return false
        }

        // The prepared document can replace the loader's JavaScript binding,
        // but a new selection of the same row must not inherit readiness.
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        activeRendersByURL[key]?.hasDispatchedHTML = true
        completedRenderOwner = CompletedRenderOwner(
            key: key, generation: generation, loadRevision: render.loadRevision,
            accountSession: render.accountSession, accountBoundaryID: render.accountBoundaryID,
            progressSource: render.progressSource,
            contentIsCurrent: { [weak self, weak readerContent, weak navigator] in
                guard let self, let readerContent, navigator?.isCurrent(issued) == true else { return false }
                return selectionIsCurrent() && !content.isInvalidated
                    && urlsMatchWithoutHashForHotfix(url, readerContent.pageURL)
                    && self.readerModeContentIsCurrent(content, readerContent: readerContent)
            },
            awaitsFontFirstPaint: awaitsFontFirstPaint,
            navigator: navigator, navigationIntent: navigator.navigationIntent, issuedDataNavigation: issued
        )
        expectedSyntheticReaderNavigation = PreparedReaderNavigation(navigator: navigator, intent: issued, url: baseURL)
        return true
    }

    private func isCurrentRender(for url: URL, generation: UUID) -> Bool {
        guard let render = activeRendersByURL[canonicalRenderKey(url)],
              render.loadRevision == readerModeLoadRevision,
              render.originatingContentIsCurrent(),
              render.hasDispatchedHTML || render.progressSource?.canContinue != false else { return false }
        return readerModeRenderGenerationIsCurrent(
            activeGeneration: render.generation,
            expectedGeneration: generation,
            taskIsCancelled: Task.isCancelled
        )
    }

    private func cancelReaderModeLoad(
        for url: URL,
        ifOwnedBy generation: UUID,
        readerContent: ReaderContent,
        originatingContentIsCurrent: @MainActor () -> Bool
    ) {
        guard ownsRender(for: url, generation: generation) else { return }
        guard originatingContentIsCurrent(),
              let render = activeRendersByURL[canonicalRenderKey(url)],
              render.hasDispatchedHTML || render.progressSource?.canContinue != false else {
            let key = canonicalRenderKey(url)
            if activeRendersByURL[key]?.hasDispatchedHTML != true {
                retireRender(forKey: key, ifOwnedBy: generation)
            }
            return
        }
        ReaderSnippetFinalDocumentDiagnostics.record("render-cancel", contentURL: url, generation: generation)
        cancelReaderModeLoad(for: url, readerContent: readerContent)
    }

    private func markReaderModeLoadComplete(for url: URL, ifOwnedBy generation: UUID) {
        guard isCurrentRender(for: url, generation: generation) else { return }
        markReaderModeLoadComplete(for: url)
    }

    @MainActor
    private func shouldSkipDuplicateLoaderRender(for url: URL) -> (skip: Bool, reason: String) {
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
        if pendingKeysMatch(lastRenderedTargetURL, canonicalURL), readabilityContent != nil {
            return (true, "alreadyRenderedWithReadability")
        }
        return (false, "none")
    }

    private func finishRenderTask(for url: URL, generation: UUID) {
        let key = canonicalRenderKey(url)
        guard let render = activeRendersByURL[key], render.generation == generation else { return }
        // Dispatched HTML retains its source through the destination's readiness.
        activeRendersByURL.removeValue(forKey: key)
        if !render.hasDispatchedHTML, completedRenderOwner?.generation != generation {
            render.progressSource?.retire()
        }
    }

    private func cancelActiveRender(for url: URL) {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let key = canonicalRenderKey(canonicalURL)
        retireRender(forKey: key)
    }

    private func cancelOtherActiveRenders(except keyToKeep: String?) {
        let staleKeys = activeRendersByURL.keys.filter { $0 != keyToKeep }
        for staleKey in staleKeys {
            retireRender(forKey: staleKey)
        }
    }

    @discardableResult
    @MainActor
    private func startRenderTaskIfNeeded(
        for url: URL,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool,
        processingAccount: ReaderModeProcessingAccount?,
        progressSource: RenderProgressSource?,
        navigator: WebViewNavigator,
        operation: @escaping @ReaderViewModelActor (_ generation: UUID) async -> Void
    ) -> Bool {
        guard originatingContentIsCurrent(), progressSource?.canContinue != false else { return false }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let key = canonicalRenderKey(canonicalURL)
        cancelOtherActiveRenders(except: key)

        // Reuse work only for its still-current owner. A replacement selection
        // at the same URL needs its own render instead of inheriting or waiting
        // for an obsolete task that will correctly discard its output.
        if hasActiveRender(for: canonicalURL), let render = activeRendersByURL[key] {
            let ownsNavigation: Bool
            if let completed = completedRenderOwner, completed.generation == render.generation {
                ownsNavigation = completed.ownsNavigation(in: navigator)
            } else {
                ownsNavigation = render.navigator === navigator && navigator.isCurrent(render.navigationIntent)
            }
            if ownsNavigation {
                return false
            }
            retireRender(forKey: key, ifOwnedBy: render.generation)
        }

        let navigationIntent = navigator.navigationIntent
        let loadRevision = readerModeLoadRevision &+ 1
        beginReaderModeLoad(for: canonicalURL)
        guard readerModeLoadRevision == loadRevision, navigator.isCurrent(navigationIntent),
              originatingContentIsCurrent() else { return false }

        let generation = UUID()
        ReaderSnippetFinalDocumentDiagnostics.record("render-start", contentURL: canonicalURL, generation: generation)
        retireCompletedRender()
        _ = publishSyntheticReaderLoaderExpectation(for: nil)
        guard readerModeLoadRevision == loadRevision, navigator.isCurrent(navigationIntent),
              originatingContentIsCurrent() else { return false }
        expectedSyntheticReaderNavigation = nil
        guard originatingContentIsCurrent(), progressSource?.canContinue != false else { return false }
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
            loadRevision: loadRevision,
            originatingContentIsCurrent: originatingContentIsCurrent,
            navigator: navigator,
            navigationIntent: navigationIntent,
            accountSession: processingAccount?.snapshot,
            accountBoundaryID: processingAccount?.access.boundaryID,
            progressSource: progressSource
        )
        return true
    }

    private enum ReaderModeRoute: String {
        case localHTML = "swiftFinalLoad"
        case capturedReadability = "webviewReadability"
        case unavailable = "unavailable"
    }

    private struct ReaderModeRouteDecision {
        let route: ReaderModeRoute
        let prefetchedContent: (any ReaderContentProtocol)?
        let prefetchedLocalHTML: String?
    }
    
    func isReaderModeLoadPending(content: any ReaderContentProtocol) -> Bool {
        return !isReaderMode && content.isReaderModeAvailable && content.isReaderModeByDefault
    }
    
    @MainActor
    private func resolveReaderModeRoute(readerContent: ReaderContent) async -> ReaderModeRoute {
        await resolveReaderModeRouteDecision(readerContent: readerContent).route
    }

    @MainActor
    private func readerModeContentIsCurrent(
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
    private func resolveReaderModeRouteDecision(readerContent: ReaderContent) async -> ReaderModeRouteDecision {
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

#if DEBUG
    @MainActor
    func readerModeRouteForTesting(readerContent: ReaderContent) async -> String {
        await resolveReaderModeRoute(readerContent: readerContent).rawValue
    }
#endif

    @MainActor
    private func readerContentRenderSnapshot(readerContent: ReaderContent) async throws -> ReaderContentRenderSnapshot? {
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
    private func showReaderView(
        readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        sourceNavigationProgressID: UUID? = nil,
        preparedSnippet: PreparedSnippetRender? = nil
    ) {
        let contentURL = readerContent.pageURL
        let cachedReadabilityContent = readabilityContent
        let cachedContainerSelector = readabilityContainerSelector
        let cachedContainerFrameInfo = readabilityContainerFrameInfo
        let renderBinding = scriptCaller.currentJavaScriptBindingToken
        let initialContent = readerContent.content
        let propagationStorage = ReaderContentLoader.ReaderModePropagationStorage()
        let capturedPropagation = initialContent.map { propagationStorage.capturingPrimary($0) } ?? propagationStorage
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        let processingAccount = readerAccountSessionAccess.map(ReaderModeProcessingAccount.init(access:))
        guard processingAccount?.isCurrent != false else { return }
        let accountSession = processingAccount?.snapshot
        let accountBoundaryID = processingAccount?.access.boundaryID
        let originatingContentIsCurrent = { @MainActor [weak self, weak readerContent] in
            guard let self, let readerContent else { return false }
            return accountSession?.identity != .transitioning
                && self.readerAccountSessionAccess?.snapshot == accountSession
                && self.readerAccountSessionAccess?.boundaryID == accountBoundaryID
                && selectionIsCurrent()
                && urlsMatchWithoutHashForHotfix(contentURL, readerContent.pageURL)
                && (initialContent.map { self.readerModeContentIsCurrent($0, readerContent: readerContent) } ?? true)
                && initialContent?.isInvalidated != true
                // Full-page preparation belongs to the native content selection;
                // mounting its destination WebView may replace the binding. An
                // in-place subframe update keeps its original document owner.
                && (cachedContainerFrameInfo?.isMainFrame != false
                    || self.ownsReaderDocumentBinding(renderBinding, scriptCaller: scriptCaller))
        }
        let publicationDateLoader = readerPublicationDateLoader
        startRenderTaskIfNeeded(
            for: contentURL,
            originatingContentIsCurrent: originatingContentIsCurrent,
            processingAccount: processingAccount,
            progressSource: sourceNavigationProgressID.map { RenderProgressSource(navigator: navigator, id: $0) },
            navigator: navigator
        ) { [weak self] generation in
            guard let self else { return }
            guard await self.isCurrentRender(for: contentURL, generation: generation) else {
                return
            }
            guard await originatingContentIsCurrent() else { return }
            let routeDecision = await self.resolveReaderModeRouteDecision(readerContent: readerContent)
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
                    prefetchedContent: routeDecision.prefetchedContent,
                    prefetchedLocalHTML: routeDecision.prefetchedLocalHTML,
                    propagationStorage: capturedPropagation,
                    selectionIsCurrent: selectionIsCurrent,
                    originatingContentIsCurrent: originatingContentIsCurrent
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
                    if let preparedSnippet, contentSnapshot == preparedSnippet.metadata,
                       cachedReadabilityContent.utf8.elementsEqual(preparedSnippet.html.utf8) {
                        // Reuse only the metadata used to prepare this loader's
                        // canonical document; a later edit still rebuilds it.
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
                        originatingContentIsCurrent: originatingContentIsCurrent
                    )
                } catch is CancellationError {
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
    private func showReaderViewUsingSwiftProcessing(
        readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        renderURL: URL,
        renderGeneration: UUID,
        renderBinding: WebViewScriptCaller.JavaScriptBindingToken?,
        prefetchedContent: (any ReaderContentProtocol)? = nil,
        prefetchedLocalHTML: String? = nil,
        propagationStorage: ReaderContentLoader.ReaderModePropagationStorage,
        selectionIsCurrent: @escaping @Sendable () -> Bool,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool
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
            let resolvedContentURL = content.url
            let capturedPropagation = propagationStorage.capturingPrimary(content)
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
            let alreadyCanonical = hasCanonicalReadabilityMarkup(in: html)
            if alreadyCanonical {
                resolvedReadabilityHTML = rebuildCanonicalStoredReadabilityHTML(
                    html: html,
                    contentURL: resolvedContentURL,
                    storedTitle: content.title
                )
            } else {
                let publicationDateFallback: String?
                if let readerPublicationDateLoader {
                    publicationDateFallback = await readerPublicationDateLoader(resolvedContentURL)
                } else {
                    publicationDateFallback = await readerContentPublicationDateFallback(for: content)
                }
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
                    originatingContentIsCurrent: originatingContentIsCurrent
                )
                return
            }

            readabilityContent = nil
            let directHTML = prepareHTMLForDirectLoad(html)
            guard ownsContent() else { return }
            let displayURL = readerContent.pageURL.canonicalReaderContentURLForHotfix()
            guard dispatchPreparedHTML(
                Data(directHTML.utf8), baseURL: displayURL, for: contentURL, generation: renderGeneration,
                navigator: navigator, readerContent: readerContent, content: content
            ) else {
                cancelReaderModeLoad(
                    for: contentURL, ifOwnedBy: renderGeneration, readerContent: readerContent,
                    originatingContentIsCurrent: originatingContentIsCurrent
                )
                return
            }
        } catch is CancellationError {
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
    
    /// `readerContent` is used to verify current reader state before loading processed `content`
    @MainActor
    internal func showReadabilityContent(
        readerContent: ReaderContent,
        readabilityContent: String,
        articleTitleSourceHTML: String? = nil,
        propagationStorage: ReaderContentLoader.ReaderModePropagationStorage = .init(),
        renderToSelector: String?,
        in frameInfo: WKFrameInfo?,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator,
        renderURL: URL,
        renderGeneration: UUID,
        renderBinding: WebViewScriptCaller.JavaScriptBindingToken?,
        selectionIsCurrent: @escaping @Sendable () -> Bool,
        originatingContentIsCurrent: @escaping @MainActor () -> Bool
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
        let capturedPropagation = preparedPropagation.capturingPrimary(content)
        let originalTitle = capturedPropagation.capturedPrimaryTitle ?? content.title
        let repairsArticleTitle = !url.isSnippetURL && !url.isEBookURL && !url.isFileURL
            && !url.isNativeReaderView && !url.isReaderFileURL
        let sourceHTMLForTitleRepair = repairsArticleTitle ? (articleTitleSourceHTML ?? readabilityContent) : nil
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
        let resolvedTitleIfNeeded: String? = {
            guard !repairsArticleTitle, content.title.isEmpty else { return nil }
            return (resolvedStoredHTML ?? content.html)?
                .strippingHTML()
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .first?
                .truncate(36) ?? ""
        }()
        let titleForDisplay = content.titleForDisplay
        let needsAsyncWrite =
            content.isReaderModeByDefault == false
            || content.isReaderModeAvailable == true
            || content.isReaderModeOfferHidden == true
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
            try await content.asyncWrite(
                account: processingAccount.map { (access: $0.access, snapshot: $0.snapshot) },
                admittingMutation: selectionIsCurrent
            ) { _, content in
                guard selectionIsCurrent(), !Task.isCancelled else { throw CancellationError() }
                var changed = false
                if !content.isReaderModeByDefault {
                    content.isReaderModeByDefault = true
                    changed = true
                }
                if content.isReaderModeAvailable {
                    content.isReaderModeAvailable = false
                    changed = true
                }
                if content.isReaderModeOfferHidden {
                    content.isReaderModeOfferHidden = false
                    changed = true
                }
                if !url.isEBookURL && !url.isFileURL && !url.isNativeReaderView {
                    if let resolvedStoredHTML, content.html != resolvedStoredHTML {
                        content.html = resolvedStoredHTML
                        changed = true
                    }
                    if let resolvedTitleIfNeeded, !resolvedTitleIfNeeded.isEmpty, content.title.isEmpty {
                        content.title = resolvedTitleIfNeeded
                        changed = true
                    }
                    if !content.rssContainsFullContent {
                        content.rssContainsFullContent = true
                        changed = true
                    }
                }
                if changed { try content.refreshChangeMetadataThrowing(explicitlyModified: true) }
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
        let imageURLToDisplay = try await content.imageURLToDisplay()
        guard ownsContent() else {
            return
        }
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
            
            if let processReadabilityContent, !prefersDirectSnippetReadabilityParse {
                doc = try await processReadabilityContent(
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
            ReaderSnippetFinalDocumentDiagnostics.record("readability-returned", contentURL: requestedURL, generation: renderGeneration)
            if prefersDirectSnippetReadabilityParse {
                doc = try await processPersistedSnippetWithCurrentReadabilityProcessor(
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
                guard await ownsContent() else {
                    return
                }
            }
            let derivedTitle = repairsArticleTitle ? nil : (titleFromReadabilityDocument(doc) ?? titleForDisplay)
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
                _ = try? updateSnippetReaderTitleIfNeeded(in: doc, title: cleanedSnippetTitle)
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
            let awaitsFontFirstPaint: Bool
            if frameInfo?.isMainFrame != false, let family = await managedFirstPaintFontFamily(for: url) {
                awaitsFontFirstPaint = (try? armReaderFontFirstPaint(in: doc, horizontalFamily: family)) == true
            } else {
                awaitsFontFirstPaint = false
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
            let serializedHTMLBytes = try doc.outerHtmlUTF8()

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
                    let replacedContent: Bool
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
                        replacedContent = true
                    } else {
                        guard let frameReplacementBinding,
                              scriptCaller.currentJavaScriptBindingToken == frameReplacementBinding else {
                            throw CancellationError()
                        }
                        let result = try await scriptCaller.evaluateJavaScript(
                            replacementScript + "\n" + readerModeInitializationScript + "\nreturn root != null",
                            arguments: replacementArguments, in: frameInfo,
                            requiring: frameReplacementBinding)
                        replacedContent = result as? Bool == true
                    }
                    guard ownsContent(), isCurrentRender(
                        for: requestedURL,
                        generation: renderGeneration
                    ) else {
                        return
                    }
                    guard scriptCaller.currentJavaScriptBindingToken == frameReplacementBinding else {
                        return
                    }
                    markReaderModeLoadComplete(for: url, ifOwnedBy: renderGeneration)
                    guard replacedContent else { return }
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
                    guard dispatchPreparedHTML(
                        transformedHTMLData, baseURL: displayURL, for: requestedURL, generation: renderGeneration,
                        navigator: navigator, readerContent: readerContent, content: content,
                        awaitsFontFirstPaint: awaitsFontFirstPaint
                    ) else {
                        clearSyntheticReaderLoaderExpectation(ifOwnedBy: expectationReceipt)
                        cancelReaderModeLoad(
                            for: requestedURL, ifOwnedBy: renderGeneration,
                            readerContent: readerContent,
                            originatingContentIsCurrent: originatingContentIsCurrent
                        )
                        return
                    }
                    ReaderSnippetFinalDocumentDiagnostics.record(
                        "html-dispatch", contentURL: requestedURL, generation: renderGeneration
                    )
#if DEBUG
                    if let readerDocumentDispatchedForTesting {
                        await readerDocumentDispatchedForTesting()
                    }
#endif
                }
                // Storage discovery and title repair are outside the visible dispatch.
                // The original selection, not the completed render token, owns them.
                guard !url.isSnippetURL, originatingContentIsCurrent(),
                      selectionIsCurrent(), !Task.isCancelled else { return }
                let propagationTask = Task(priority: .utility) { @ReaderViewModelActor in
                    await propagateReaderModeDefaults(
                        for: url,
                        primaryKey: primaryRecordCompoundKey,
                        primaryClassName: primaryRecordClassName,
                        storage: capturedPropagation,
                        readabilityHTML: readabilityContent,
                        fallbackTitle: titleForDisplay,
                        derivedTitle: derivedTitle,
                        articleTitleSourceHTML: sourceHTMLForTitleRepair,
                        originalTitle: originalTitle,
                        processingAccount: processingAccount,
                        permitsCommit: selectionIsCurrent
                    )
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
    private func processReadabilityHTMLInSwift(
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
    private func handleNavigationCommitted(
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
        if let sourceNavigationProgressID,
           !navigator.canContinueReaderModeNavigation(from: sourceNavigationProgressID) {
            throw CancellationError()
        }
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
        try requireCurrentDocument()

        // A hash-only change within an already rendered Reader document is
        // just a location update. Preserve its completed render and cached
        // readability state; there is no replacement document to initialize.
        let canonicalNavigationURL = newState.pageURL.canonicalReaderContentURLForHotfix()
        if isSameDocumentNavigation,
           isReaderMode,
           hasRenderedReadabilityContent,
           urlsMatchWithoutHashForHotfix(canonicalNavigationURL, committedURL),
           lastRenderedTargetURL?.matchesReaderURL(committedURL) == true {
            return
        }

        // The loader is transient. Install fonts and document keys on its destination.
        if !newState.pageURL.isReaderURLLoaderURL {
            ReaderSnippetFinalDocumentDiagnostics.record("font-injection-start", contentURL: newState.pageURL)
            await injectSharedFontIfNeeded(
                scriptCaller: scriptCaller,
                pageURL: committedURL,
                requiring: navigationBindingToken
            )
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
        if let render = activeRendersByURL[renderKey] {
            if let sourceNavigationProgressID, render.progressSource?.id == sourceNavigationProgressID,
               hasActiveRender(for: committedURL) {
                // A duplicate commit joins the existing render without clearing its captured HTML.
                onProgressSourceTransferred()
                return
            }
            let replacesLoader = sourceNavigationProgressID != nil
                && render.progressSource?.id != sourceNavigationProgressID
            if replacesLoader || (!render.hasDispatchedHTML && !render.originatingContentIsCurrent()) {
                retireRender(forKey: renderKey, ifOwnedBy: render.generation)
            }
        }

        try requireCurrentDocument()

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
            try requireCurrentDocument()
            let duplicateLoaderRender = shouldSkipDuplicateLoaderRender(for: committedURL)
            if duplicateLoaderRender.skip { return }
            let activeReaderFileManager = readerFileManager ?? .shared
            let html: String?
            do {
                html = try await content.htmlToDisplay(readerFileManager: activeReaderFileManager)
            } catch {
                // A late read failure has no authority to trigger the caller's
                // current-page cleanup after this selection has been retired.
                try requireCurrentDocument()
                throw error
            }
            try requireCurrentDocument()
            if let html {
                var preparedSnippet: PreparedSnippetRender?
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
                        preparedSnippet = PreparedSnippetRender(metadata: snapshot, html: preparedHTML)
                    } else {
                        readabilityContent = hasCanonicalReadabilityMarkup(in: html) ? html : nil
                    }
                } else if hasCanonicalReadabilityMarkup(in: html) {
                    readabilityContent = html
                } else {
                    readabilityContent = nil
                }
                try requireCurrentDocument()
                readerContent.isRenderingReaderHTML = true
                // Publication can synchronously replace the selected content.
                // Do not let this callback adopt that successor's render.
                try requireCurrentDocument()
                showReaderView(
                    readerContent: readerContent,
                    scriptCaller: scriptCaller,
                    navigator: navigator,
                    sourceNavigationProgressID: sourceNavigationProgressID,
                    preparedSnippet: preparedSnippet
                )
                if let sourceNavigationProgressID,
                   activeRendersByURL[renderKey]?.progressSource?.id == sourceNavigationProgressID {
                    onProgressSourceTransferred()
                }
            } else {
                navigator.load(URLRequest(url: committedURL))
            }
        }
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
            if let pendingLoaderKey, pendingLoaderKey == pageKey || pendingLoaderKey == pendingKey {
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

    private enum NavigationFinishedDeferral {
        case loader
        case synthetic
        case pending
    }

    private func navigationFinishedDeferral(newState: WebViewState) -> NavigationFinishedDeferral? {
        guard let pendingReaderModeURL else { return nil }

        if pendingKeysMatch(pendingReaderModeURL, newState.pageURL),
           let renderOwner = completedRenderOwner,
           renderOwner.key == canonicalRenderKey(newState.pageURL),
           renderOwner.awaitsFontFirstPaint,
           renderOwner.contentIsCurrent?() == true,
           preparedReaderNavigationIsCurrent() {
            // WebKit can finish before the selected face or the document's
            // fallback deadline. Only the exact render-ready receipt settles it.
            return .pending
        }

        if newState.pageURL.isReaderURLLoaderURL {
            let renderKey = canonicalRenderKey(pendingReaderModeURL)
            if activeRendersByURL[renderKey]?.progressSource != nil
                || (completedRenderOwner?.key == renderKey && completedRenderOwner?.progressSource != nil) {
                // Finishing the loader does not finish its prepared destination.
                return .loader
            }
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

private let readerModeDisableInjectedStylingForEbookLayoutDiagnosis = false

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

fileprivate let readerFontSizeStylePattern = #"(?i)(<body[^>]*\bstyle="[^"]*)font-size:\s*[\d.]+px"#
fileprivate let readerFontSizeStyleRegex = try! NSRegularExpression(pattern: readerFontSizeStylePattern, options: .caseInsensitive)

fileprivate let bodyStylePattern = #"(?i)(<body[^>]*\bstyle=")([^"]*)(")"#
fileprivate let bodyStyleRegex = try! NSRegularExpression(pattern: bodyStylePattern, options: .caseInsensitive)

fileprivate func rewriteManabiReaderFontSizeStyle(in htmlBytes: [UInt8], newFontSize: Double) -> [UInt8] {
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
