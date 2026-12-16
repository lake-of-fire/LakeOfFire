import Foundation
import CryptoKit
import SwiftUtilities

public extension URL {
    var canUseHTMLForReaderContentKey: Bool {
        absoluteString.hasPrefix("about:") || absoluteString.hasPrefix("internal://local")
    }
}

/// New keys identify the original bytes, with separate domains for URLs,
/// snippets and sentence text. A legacy key is only a lookup candidate.
/// Preserve the actual primary key of a verified legacy object so CloudKit
/// names, pending mutations and graph references still point at that row.
public enum ReaderPersistentIdentity {
    public static func url(_ url: URL) -> String { "v2u-" + digest(url.absoluteString) }
    public static func html(_ html: String) -> String { "v2h-" + digest(html) }
    public static func sentence(_ normalizedText: String) -> String { "v2s-" + digest(normalizedText) }

    private static func digest(_ value: String) -> String {
        let alphabet = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(alphabet[Int(byte >> 4)])
            bytes.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func legacy(_ value: String) -> String {
        String(format: "%02X", stableHash(value))
    }

    public static func matchesURL(_ key: String, _ url: URL) -> Bool {
        key == self.url(url) || key == legacy(url.absoluteString)
    }
}

public enum ReaderShareUtilities {
    public static func snippetURL(forKey key: String) -> URL? {
        URL(string: "about:snippet?key=\(key)")
    }

    public static func textToHTML(_ text: String, forceRaw: Bool = false) -> String {
        if forceRaw {
            return makeEscapedHTMLBody(fromPlainText: text)
        }
        return makeHTMLBody(fromPlainText: text)
    }

    public static func makeCompoundKey(url: URL?, html: String?) -> String? {
        if let url, !url.canUseHTMLForReaderContentKey || html == nil {
            return ReaderPersistentIdentity.url(url)
        }
        return html.map(ReaderPersistentIdentity.html)
    }

    private static func escapeHTML(_ text: String) -> String {
        var escaped = text
        let mappings: [(String, String)] = [
            ("&", "&amp;"),
            ("\"", "&quot;"),
            ("'", "&#39;"),
            ("<", "&lt;"),
            (">", "&gt;")
        ]
        for (source, replacement) in mappings {
            escaped = escaped.replacingOccurrences(of: source, with: replacement)
        }
        return escaped
    }

    private static func makeHTMLBody(fromPlainText text: String) -> String {
        let paragraphHTML = makeParagraphHTML(fromPlainText: text) { $0 }
        return "<html><body>\(paragraphHTML)</body></html>"
    }

    private static func makeEscapedHTMLBody(fromPlainText text: String) -> String {
        let paragraphHTML = makeParagraphHTML(fromPlainText: text, escape: escapeHTML)
        return "<html><body>\(paragraphHTML)</body></html>"
    }

    private static func normalizeLineBreaks(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    private static func makeParagraphHTML(
        fromPlainText text: String,
        escape: (String) -> String
    ) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: .newlines)
        var paragraphs = [String]()
        var currentLines = [String]()

        func flushParagraph() {
            guard !currentLines.isEmpty else { return }
            let joined = currentLines.joined(separator: "<br>")
            paragraphs.append(joined)
            currentLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                flushParagraph()
            } else {
                currentLines.append(escape(line))
            }
        }
        flushParagraph()

        if paragraphs.isEmpty {
            let escaped = escape(normalized)
            return normalizeLineBreaks(escaped)
        }

        return paragraphs.map { "<p>\($0)</p>" }.joined()
    }
}
