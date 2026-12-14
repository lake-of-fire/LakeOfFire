import Foundation

/// Lightweight CommonMark/pasteboard Markdown-to-HTML converter with Japanese
/// full-width / 4-space paragraph indent break handling.
public enum PasteboardHTMLGenerator {
    private static let maxBlockDepth = 16
    private static let maxInlineDepth = 16
    private static let escapablePunctuation: Set<Character> = Set("\\`*_{}[]()#+-.!~")

    public static func generateHTML(from markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return renderBlocks(lines, depth: 0)
    }

    // MARK: - Block Rendering

    private static func renderBlocks(_ lines: [String], depth: Int) -> String {
        var html = ""
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }
            if let fence = parseFenceOpen(trimmed) {
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if isFenceClose(lines[i].trimmingCharacters(in: .whitespaces), fence: fence) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                html.append("<pre><code>\(escapeHTML(codeLines.joined(separator: "\n")))</code></pre>\n")
                continue
            }
            if let (level, content) = parseHeading(trimmed) {
                html.append("<h\(level)>\(renderInline(content, depth: 0))</h\(level)>\n")
                i += 1
                continue
            }
            if isHorizontalRule(trimmed) {
                html.append("<hr/>\n")
                i += 1
                continue
            }
            if trimmed.hasPrefix(">") && depth < maxBlockDepth {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var stripped = String(qt.dropFirst())
                    if stripped.hasPrefix(" ") { stripped.removeFirst() }
                    quoteLines.append(stripped)
                    i += 1
                }
                html.append("<blockquote>\n\(renderBlocks(quoteLines, depth: depth + 1))</blockquote>\n")
                continue
            }
            if unorderedListItem(line) != nil {
                html.append(renderList(lines, index: &i, tag: "ul", parseItem: unorderedListItem))
                continue
            }
            if orderedListItem(line) != nil {
                html.append(renderList(lines, index: &i, tag: "ol", parseItem: orderedListItem))
                continue
            }

            var paragraphLines: [String] = []
            while i < lines.count {
                let current = lines[i]
                let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                if currentTrimmed.isEmpty { break }
                if !paragraphLines.isEmpty && startsNewBlock(current, trimmed: currentTrimmed, depth: depth) {
                    break
                }
                paragraphLines.append(current)
                i += 1
            }
            html.append("<p>\(renderParagraphLines(paragraphLines))</p>\n")
        }
        return html
    }

    private static func renderList(
        _ lines: [String],
        index: inout Int,
        tag: String,
        parseItem: (String) -> String?
    ) -> String {
        var items: [String] = []
        while index < lines.count, let item = parseItem(lines[index]) {
            items.append("<li>\(renderInline(item, depth: 0))</li>")
            index += 1
        }
        return "<\(tag)>\n\(items.joined(separator: "\n"))\n</\(tag)>\n"
    }

    private static func startsNewBlock(_ line: String, trimmed: String, depth: Int) -> Bool {
        parseFenceOpen(trimmed) != nil
            || parseHeading(trimmed) != nil
            || isHorizontalRule(trimmed)
            || (depth < maxBlockDepth && trimmed.hasPrefix(">"))
            || unorderedListItem(line) != nil
            || orderedListItem(line) != nil
    }

    private static func renderParagraphLines(_ lines: [String]) -> String {
        var result = ""
        for (idx, line) in lines.enumerated() {
            let content: String
            let hasHardBreak: Bool
            let hasNextLine = idx + 1 < lines.count
            if hasNextLine && line.hasSuffix("  ") {
                content = String(line.dropLast(2))
                hasHardBreak = true
            } else if hasNextLine && line.hasSuffix("\\")
                        && !line.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2) {
                content = String(line.dropLast())
                hasHardBreak = true
            } else {
                content = line
                hasHardBreak = false
            }

            result.append(renderInline(content, depth: 0))
            if hasNextLine {
                let next = lines[idx + 1]
                if next.hasPrefix("　") || next.hasPrefix("    ") {
                    result.append("<br/><br/>")
                } else if hasHardBreak {
                    result.append("<br/>")
                } else {
                    result.append("\n")
                }
            }
        }
        return result
    }

    // MARK: - Block Parsing

    private static func parseFenceOpen(_ trimmed: String) -> (char: Character, count: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        // Backtick info strings cannot contain backticks per CommonMark.
        if first == "`", trimmed.dropFirst(count).contains("`") { return nil }
        return (first, count)
    }

    private static func isFenceClose(_ trimmed: String, fence: (char: Character, count: Int)) -> Bool {
        let count = trimmed.prefix(while: { $0 == fence.char }).count
        guard count >= fence.count else { return false }
        return trimmed.dropFirst(count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == "#" && hashes < 6 {
            hashes += 1
            idx = trimmed.index(after: idx)
        }
        guard hashes > 0, idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let rest = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        return (hashes, rest)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func unorderedListItem(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.count >= 2 else { return nil }
        let first = trimmed.first!
        let second = trimmed[trimmed.index(after: trimmed.startIndex)]
        guard (first == "-" || first == "*" || first == "+") && second == " " else { return nil }
        return String(trimmed.dropFirst(2))
    }

    private static func orderedListItem(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var idx = trimmed.startIndex
        var digits = 0
        while idx < trimmed.endIndex && trimmed[idx].isASCII && trimmed[idx].isNumber {
            digits += 1
            idx = trimmed.index(after: idx)
        }
        guard digits > 0, idx < trimmed.endIndex, trimmed[idx] == "." else { return nil }
        let afterDot = trimmed.index(after: idx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        return String(trimmed[trimmed.index(after: afterDot)...])
    }

    // MARK: - Inline Rendering

    private struct DelimiterScanKey: Hashable {
        let char: Character
        let length: Int
    }

    private struct InlineScanState {
        // Earliest start index where scanning to the end of `chars` found no closing run
        // for a given (delimiter, length) pair; prevents O(N^2) rescans on unclosed runs.
        var earliestFailedClosingStart: [DelimiterScanKey: Int] = [:]
        // Lazily computed balanced `[`/`]` and `(`/`)` match maps (O(N) once per line)
        // to prevent O(N^2) scans on unclosed `[` or `(`.
        private var bracketMatches: [Int: Int]?
        private var parenMatches: [Int: Int]?

        mutating func closingBracket(in chars: [Character], for openBracket: Int) -> Int? {
            if bracketMatches == nil {
                bracketMatches = PasteboardHTMLGenerator.computeBalancedDelimiterMatches(
                    in: chars,
                    open: "[",
                    close: "]"
                )
            }
            return bracketMatches?[openBracket]
        }

        mutating func closingParen(in chars: [Character], for openParen: Int) -> Int? {
            if parenMatches == nil {
                parenMatches = PasteboardHTMLGenerator.computeBalancedDelimiterMatches(
                    in: chars,
                    open: "(",
                    close: ")"
                )
            }
            return parenMatches?[openParen]
        }
    }

    private static func renderInline(_ text: String, depth: Int) -> String {
        guard depth < maxInlineDepth else { return escapeHTML(text) }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        let count = chars.count
        var scanState = InlineScanState()
        var i = 0
        while i < count {
            let c = chars[i]
            if c == "\\" && i + 1 < count && escapablePunctuation.contains(chars[i + 1]) {
                appendEscapedHTML(chars[i + 1], to: &out)
                i += 2
                continue
            }
            if c == "`" {
                var tickCount = 0
                while i + tickCount < count && chars[i + tickCount] == "`" { tickCount += 1 }
                let searchStart = i + tickCount
                let key = DelimiterScanKey(char: "`", length: tickCount)
                let knownFailed = scanState.earliestFailedClosingStart[key].map { searchStart >= $0 } ?? false
                if !knownFailed, let end = findClosingBackticks(chars, from: searchStart, count: tickCount) {
                    var code = String(chars[searchStart..<end])
                    if code.count >= 2 && code.first == " " && code.last == " " && code.contains(where: { $0 != " " }) {
                        code.removeFirst()
                        code.removeLast()
                    }
                    out.append("<code>\(escapeHTML(code))</code>")
                    i = end + tickCount
                    continue
                } else if !knownFailed {
                    scanState.earliestFailedClosingStart[key] = searchStart
                }
                out.append(String(repeating: "`", count: tickCount))
                i += tickCount
                continue
            }
            if c == "!" && i + 1 < count && chars[i + 1] == "[" {
                if let (alt, url, nextIndex) = parseLink(chars, from: i + 1, allowMailto: false, scanState: &scanState) {
                    out.append("<img src=\"\(escapeAttribute(url))\" alt=\"\(escapeAttribute(alt))\"/>")
                    i = nextIndex
                    continue
                }
            }
            if c == "[" {
                if let (label, url, nextIndex) = parseLink(chars, from: i, allowMailto: true, scanState: &scanState) {
                    out.append("<a href=\"\(escapeAttribute(url))\">\(renderInline(label, depth: depth + 1))</a>")
                    i = nextIndex
                    continue
                }
            }
            if c == "*" || c == "_" {
                if let (inner, nextIndex) = matchEmphasisSpan(chars, at: i, char: c, length: 3, scanState: &scanState) {
                    out.append("<strong><em>\(renderInline(inner, depth: depth + 1))</em></strong>")
                    i = nextIndex
                    continue
                }
                if let (inner, nextIndex) = matchEmphasisSpan(chars, at: i, char: c, length: 2, scanState: &scanState) {
                    out.append("<strong>\(renderInline(inner, depth: depth + 1))</strong>")
                    i = nextIndex
                    continue
                }
                if let (inner, nextIndex) = matchEmphasisSpan(chars, at: i, char: c, length: 1, scanState: &scanState) {
                    out.append("<em>\(renderInline(inner, depth: depth + 1))</em>")
                    i = nextIndex
                    continue
                }
            } else if c == "~" {
                if let (inner, nextIndex) = matchEmphasisSpan(chars, at: i, char: "~", length: 2, scanState: &scanState) {
                    out.append("<del>\(renderInline(inner, depth: depth + 1))</del>")
                    i = nextIndex
                    continue
                }
            }
            appendEscapedHTML(c, to: &out)
            i += 1
        }
        return out
    }

    // MARK: - Inline Parsing & Security

    private static func matchEmphasisSpan(
        _ chars: [Character],
        at index: Int,
        char: Character,
        length: Int,
        scanState: inout InlineScanState
    ) -> (inner: String, nextIndex: Int)? {
        guard index + length <= chars.count else { return nil }
        for offset in 0..<length where chars[index + offset] != char {
            return nil
        }
        guard canOpenEmphasis(chars, at: index, runLength: length, char: char) else {
            return nil
        }
        let searchStart = index + length
        let key = DelimiterScanKey(char: char, length: length)
        if let failedStart = scanState.earliestFailedClosingStart[key], searchStart >= failedStart {
            return nil
        }
        guard let end = findClosingRun(chars, from: searchStart, char: char, length: length) else {
            scanState.earliestFailedClosingStart[key] = searchStart
            return nil
        }
        return (String(chars[searchStart..<end]), end + length)
    }

    private static func findClosingBackticks(_ chars: [Character], from start: Int, count: Int) -> Int? {
        var i = start
        let total = chars.count
        while i < total {
            if chars[i] == "`" {
                var run = 0
                while i + run < total && chars[i + run] == "`" { run += 1 }
                if run == count { return i }
                i += run
                continue
            }
            i += 1
        }
        return nil
    }

    private static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber
    }

    private static func canOpenEmphasis(_ chars: [Character], at index: Int, runLength: Int, char: Character) -> Bool {
        let afterIdx = index + runLength
        guard afterIdx < chars.count else { return false }
        let after = chars[afterIdx]
        if after.isWhitespace || after == char { return false }
        if char == "_", index > 0 && isWordChar(chars[index - 1]) { return false }
        return true
    }

    private static func canCloseEmphasis(_ chars: [Character], at index: Int, runLength: Int, char: Character) -> Bool {
        guard index > 0 else { return false }
        if chars[index - 1].isWhitespace { return false }
        let afterIdx = index + runLength
        if char == "_", afterIdx < chars.count && isWordChar(chars[afterIdx]) { return false }
        return true
    }

    private static func findClosingRun(_ chars: [Character], from start: Int, char: Character, length: Int) -> Int? {
        var i = start
        let total = chars.count
        while i + length <= total {
            if chars[i] == "\\" && i + 1 < total {
                i += 2
                continue
            }
            if chars[i] == char {
                var run = 0
                while i + run < total && chars[i + run] == char { run += 1 }
                if run == length && i > start && canCloseEmphasis(chars, at: i, runLength: length, char: char) {
                    return i
                }
                i += run
                continue
            }
            i += 1
        }
        return nil
    }

    private static func computeBalancedDelimiterMatches(
        in chars: [Character],
        open: Character,
        close: Character
    ) -> [Int: Int] {
        var stack: [Int] = []
        var matches: [Int: Int] = [:]
        let total = chars.count
        var i = 0
        while i < total {
            if chars[i] == "\\" && i + 1 < total {
                i += 2
                continue
            }
            if chars[i] == open {
                stack.append(i)
            } else if chars[i] == close, let openIndex = stack.popLast() {
                matches[openIndex] = i
            }
            i += 1
        }
        return matches
    }

    private static func parseLink(
        _ chars: [Character],
        from openBracket: Int,
        allowMailto: Bool,
        scanState: inout InlineScanState
    ) -> (String, String, Int)? {
        guard let closeBracket = scanState.closingBracket(in: chars, for: openBracket),
              closeBracket + 1 < chars.count,
              chars[closeBracket + 1] == "(",
              let closeParen = scanState.closingParen(in: chars, for: closeBracket + 1) else {
            return nil
        }
        let rawDestination = String(chars[(closeBracket + 2)..<closeParen])
        guard let url = sanitizedURL(rawDestination, allowMailto: allowMailto) else { return nil }
        let label = String(chars[(openBracket + 1)..<closeBracket])
        return (label, url, closeParen + 1)
    }

    private static func sanitizedURL(_ rawDestination: String, allowMailto: Bool) -> String? {
        var candidate = rawDestination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        // Strip optional CommonMark title after whitespace, e.g. `https://example.com "Title"`.
        if let spaceIdx = candidate.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let afterSpace = candidate[spaceIdx...].trimmingCharacters(in: .whitespaces)
            if (afterSpace.hasPrefix("\"") && afterSpace.hasSuffix("\"") && afterSpace.count >= 2)
                || (afterSpace.hasPrefix("'") && afterSpace.hasSuffix("'") && afterSpace.count >= 2) {
                candidate = String(candidate[..<spaceIdx])
            }
        }
        if candidate.hasPrefix("<") && candidate.hasSuffix(">") && candidate.count >= 2 {
            candidate = String(candidate.dropFirst().dropLast())
        }
        guard !candidate.isEmpty else { return nil }

        // Reject ASCII control characters (prevents scheme obfuscation like `java\tscript:`).
        for scalar in candidate.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F {
                return nil
            }
        }

        // Inspect scheme: any `:` appearing before the first `/`, `?`, or `#` denotes a scheme.
        let scalars = candidate.unicodeScalars
        if let delimiter = scalars.firstIndex(where: { $0 == ":" || $0 == "/" || $0 == "?" || $0 == "#" }),
           scalars[delimiter] == ":" {
            let scheme = String(scalars[..<delimiter]).lowercased()
            let isAllowed = scheme == "http" || scheme == "https" || (allowMailto && scheme == "mailto")
            guard isAllowed else { return nil }
        }

        return candidate
    }

    // MARK: - HTML Escaping

    private static func appendEscapedHTML(_ character: Character, to output: inout String, attribute: Bool = false) {
        // HTML delimiters are individual scalars, even when a combining
        // mark or variation selector belongs to the same Swift Character.
        for scalar in character.unicodeScalars {
            switch scalar {
            case "&": output.append("&amp;")
            case "<": output.append("&lt;")
            case ">": output.append("&gt;")
            case "\"" where attribute: output.append("&quot;")
            case "'" where attribute: output.append("&#39;")
            default: output.unicodeScalars.append(scalar)
            }
        }
    }

    private static func escapeHTML(_ string: String) -> String {
        var output = ""
        output.reserveCapacity(string.count)
        for character in string {
            appendEscapedHTML(character, to: &output)
        }
        return output
    }

    private static func escapeAttribute(_ string: String) -> String {
        var output = ""
        output.reserveCapacity(string.count)
        for character in string {
            appendEscapedHTML(character, to: &output, attribute: true)
        }
        return output
    }
}
