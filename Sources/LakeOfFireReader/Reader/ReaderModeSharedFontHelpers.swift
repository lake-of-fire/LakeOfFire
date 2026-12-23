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


/// Opt-in task-local context enabling zero-reparse `DataNode` storage for
/// injected `<m-s>`/`<m-m>`/`<ruby>` markup during production WebView rendering
/// of non-ebook Reader Mode articles. Direct callers and unit tests that inspect
/// the returned `SwiftSoup.Document` with DOM selectors keep full `Element` trees.
public enum ReaderModeRawHTMLDataNodeContext {
    @TaskLocal public static var allowsRawDataNodes: Bool = false
}

func stripTemplateTagsForSanitize(_ html: String) -> String {
    guard html.range(of: "<template", options: .caseInsensitive) != nil else {
        return html
    }
    return html.replacingOccurrences(
        of: #"(?is)<template\b[^>]*>.*?</template>"#,
        with: "",
        options: .regularExpression
    )
}

func sanitizeReadabilityFragment(_ html: String) -> String {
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

func urlsMatchWithoutHashForHotfix(_ lhs: URL?, _ rhs: URL?) -> Bool {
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

enum ReaderModeRuntimeAuthorityError: Error {
    case unavailable
}

func readerFontCSSValues(horizontalFamily: String) -> (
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

struct ReaderModeSharedFontCSSValues: Equatable {
    var horizontalFamily: String
    var verticalFamily: String
    var horizontalCSSValue: String
    var verticalCSSValue: String
}

struct ReaderModeSharedFontInlinePayload {
    var combinedCSS: String
    var bootstrapScript: String
    var fontValues: ReaderModeSharedFontCSSValues
}

struct ReaderModeSharedFontBlobPayload {
    var base64CSS: String
    var identity: String

    init(base64CSS: String, identity: String) {
        self.base64CSS = base64CSS
        self.identity = identity
    }
}

enum ReaderModeSharedFontPayloadIdentity {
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

final class ReaderModeSharedFontInlinePayloadCache {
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

final class ReaderModeSharedFontBlobPayloadCache {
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

let readerModeReadabilityCSS = Readability.shared.css
let readerModeSharedFontInlinePayloadCache = ReaderModeSharedFontInlinePayloadCache()
let readerModeSharedFontBlobPayloadCache = ReaderModeSharedFontBlobPayloadCache()
let readerModeSharedFontFamilyRegex = try! NSRegularExpression(
    pattern: #"font-family:\s*['"]YuKyokasho['"]\s*;"#,
    options: []
)

enum ReaderModeJSONStringByte {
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

func readerModeJSONStringLiteral(_ string: String) -> String {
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

func readerModeJSONLineOrParagraphSeparatorThirdByte(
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

func appendReaderModeJSONUnicodeEscape(_ byte: UInt8, to output: inout [UInt8]) {
    output.append(ReaderModeJSONStringByte.backslash)
    output.append(ReaderModeJSONStringByte.lowercaseU)
    output.append(ReaderModeJSONStringByte.digit0)
    output.append(ReaderModeJSONStringByte.digit0)
    output.append(ReaderModeJSONStringByte.hexDigits[Int(byte >> 4)])
    output.append(ReaderModeJSONStringByte.hexDigits[Int(byte & 0xF)])
}

func readerModeSharedFontCSSWithVerticalAlias(_ css: String) -> String {
    let fullRange = NSRange(css.startIndex..<css.endIndex, in: css)
    let yokoCSS = readerModeSharedFontFamilyRegex.stringByReplacingMatches(
        in: css,
        options: [],
        range: fullRange,
        withTemplate: "font-family: 'YuKyokasho Yoko';"
    )
    return yokoCSS == css ? css : css + "\n" + yokoCSS
}

/// Marks generated HTTPS Reader documents whose selected face is available by runtime delivery.
func armManagedReaderFontFirstPaint(in doc: SwiftSoup.Document) throws {
    guard let root = try doc.getElementsByTag("html").first(), let head = doc.head() else { return }
    let style = try doc.createElement("style")
    try style.text("html[data-mnb-font-first-paint=\"pending\"] body { opacity: 0 !important; }")
    try head.appendChild(style)
    try root.attr("data-mnb-font-first-paint", "pending")
    try root.attr("data-mnb-font-pending", "1")
    try root.attr("data-mnb-font-ready", "0")
    try root.attr("data-mnb-reader-render-ready", "0")
    try doc.body()?.attr("data-mnb-reader-render-ready", "0")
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

func readerModeStyleDeclaration(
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

