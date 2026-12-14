import Foundation
import SwiftSoup

private let ebookHTMLEscapedAmpersand = Array("&amp;".utf8)
private let ebookHTMLEscapedDoubleQuote = Array("&quot;".utf8)
private let ebookHTMLEscapedSingleQuote = Array("&#39;".utf8)
private let ebookHTMLEscapedLessThan = Array("&lt;".utf8)
private let ebookHTMLEscapedGreaterThan = Array("&gt;".utf8)

fileprivate func appendEbookHTMLAttributeEscapedBytes(
    _ string: String,
    to output: inout Data
) {
    for byte in string.utf8 {
        switch byte {
        case EbookHTMLByte.ampersand:
            output.append(contentsOf: ebookHTMLEscapedAmpersand)
        case EbookHTMLByte.doubleQuote:
            output.append(contentsOf: ebookHTMLEscapedDoubleQuote)
        case EbookHTMLByte.singleQuote:
            output.append(contentsOf: ebookHTMLEscapedSingleQuote)
        case EbookHTMLByte.lessThan:
            output.append(contentsOf: ebookHTMLEscapedLessThan)
        case EbookHTMLByte.greaterThan:
            output.append(contentsOf: ebookHTMLEscapedGreaterThan)
        default:
            output.append(byte)
        }
    }
}

struct EBookProcessedSectionWritingHint {
    let direction: String
    let writingMode: String
}

func ebookProcessedSectionWritingHint(from url: URL) -> EBookProcessedSectionWritingHint? {
    let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let direction = queryItems
        .first(where: { $0.name == "mnbWritingDirection" })?
        .value?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    guard direction == "vertical" else { return nil }
    let requestedWritingMode = queryItems
        .first(where: { $0.name == "mnbWritingMode" })?
        .value?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    let writingMode = requestedWritingMode == "vertical-lr" ? "vertical-lr" : "vertical-rl"
    return EBookProcessedSectionWritingHint(direction: "vertical", writingMode: writingMode)
}

public struct EbookSectionPresentation: Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let revision: String
    public let bodyAttributes: [String: String]
    public let bodyStyleProperties: [String: String]

    public init(
        schemaVersion: Int = EbookSectionPresentation.currentSchemaVersion,
        revision: String,
        bodyAttributes: [String: String],
        bodyStyleProperties: [String: String]
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.bodyAttributes = bodyAttributes
        self.bodyStyleProperties = bodyStyleProperties
    }
}

private enum EbookHTMLStyleValueLocation {
    case quoted(valueStart: Int, valueEnd: Int)
    case unquoted(valueStart: Int, valueEnd: Int)
    case emptyValue(replaceRange: Range<Int>)
    case booleanAttribute(insertionIndex: Int)
}

private struct EbookHTMLDocumentTagLocations {
    var htmlOpenTagEnd: Int?
    var headOpenTagEnd: Int?
    var bodyOpenTagStart: Int?
    var bodyOpenTagEnd: Int?
    var bodyOpenTagClosingInsertionIndex: Int?
    var bodyStyleValueLocation: EbookHTMLStyleValueLocation?
}

private enum EbookHTMLDocumentTag {
    case html
    case head
    case body
}

private enum EbookHTMLByte {
    static let lessThan = UInt8(ascii: "<")
    static let greaterThan = UInt8(ascii: ">")
    static let exclamation = UInt8(ascii: "!")
    static let question = UInt8(ascii: "?")
    static let hyphen = UInt8(ascii: "-")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let slash = UInt8(ascii: "/")
    static let equals = UInt8(ascii: "=")
    static let singleQuote = UInt8(ascii: "'")
    static let doubleQuote = UInt8(ascii: "\"")
    static let ampersand = UInt8(ascii: "&")
    static let semicolon = UInt8(ascii: ";")
    static let openingBrace = UInt8(ascii: "{")
    static let closingBrace = UInt8(ascii: "}")
    static let space = UInt8(ascii: " ")
    static let horizontalTab = UInt8(ascii: "\t")
    static let lineFeed = UInt8(ascii: "\n")
    static let formFeed = UInt8(0x0C)
    static let carriageReturn = UInt8(ascii: "\r")
    static let uppercaseA = UInt8(ascii: "A")
    static let uppercaseZ = UInt8(ascii: "Z")
    static let lowercaseA = UInt8(ascii: "a")
    static let lowercaseZ = UInt8(ascii: "z")
    static let lowercaseOffset = UInt8(ascii: "a") - UInt8(ascii: "A")
}

private let ebookHTMLTagName = UTF8Arrays.html
private let ebookHeadTagName = UTF8Arrays.head
private let ebookBodyTagName = UTF8Arrays.body
private let ebookStyleAttributeName = UTF8Arrays.style
private let ebookScriptTagName = Array("script".utf8)
private let ebookTitleTagName = Array("title".utf8)
private let ebookCDATAOpenPrefix = Array("<![cdata[".utf8)
private let ebookDoctypeOpenPrefix = Array("<!doctype".utf8)

private enum EbookSectionPresentationPolicy {
    static let bodyAttributeNames: Set<String> = [
        "data-mnb-auto-scroll-on-read",
        "data-mnb-dark-theme",
        "data-mnb-ebook-title-location-visibility",
        "data-mnb-familiar-furigana-enabled",
        "data-mnb-furigana-enabled",
        "data-mnb-furigana-original-only",
        "data-mnb-jlpt-levels-enabled",
        "data-mnb-known-furigana-enabled",
        "data-mnb-learning-furigana-enabled",
        "data-mnb-learning-status-visibility",
        "data-mnb-light-theme",
        "data-mnb-mark-read-buttons-hide-with-navigation",
        "data-mnb-mark-read-buttons-visible",
        "data-mnb-presentation-revision",
        "data-mnb-presentation-schema-version",
        "data-mnb-reading-progress-enabled",
        "data-mnb-romaji-mode-enabled",
        "data-mnb-settings-initialized",
        "data-mnb-show-familiar",
        "data-mnb-show-known",
        "data-mnb-subscription-is-active",
        "data-mnb-tracking-highlights-enabled",
    ]
    static let bodyStyleNames: Set<String> = [
        "--mnb-content-font",
        "--mnb-content-vertical-font",
        "--mnb-reader-content-font-size",
        "--mnb-reader-content-rt-size",
        "--mnb-reader-max-width-override",
        "font-size",
        "font-weight",
    ]

    static func validated(_ presentation: EbookSectionPresentation?) -> EbookSectionPresentation? {
        guard let presentation,
              presentation.schemaVersion == EbookSectionPresentation.currentSchemaVersion,
              !presentation.revision.isEmpty else {
            return nil
        }
        return presentation
    }

    static func filteredBodyAttributes(
        from presentation: EbookSectionPresentation
    ) -> [String: String] {
        presentation.bodyAttributes.filter { bodyAttributeNames.contains($0.key.lowercased()) }
    }

    static func styleDeclarations(from presentation: EbookSectionPresentation) -> String {
        presentation.bodyStyleProperties
            .filter { bodyStyleNames.contains($0.key.lowercased()) && isSafeStyleValue($0.value) }
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value)!important" }
            .joined(separator: ";")
    }

    private static func isSafeStyleValue(_ value: String) -> Bool {
        !value.utf8.contains { byte in
            byte == EbookHTMLByte.semicolon
                || byte == EbookHTMLByte.openingBrace
                || byte == EbookHTMLByte.closingBrace
                || byte == EbookHTMLByte.carriageReturn
                || byte == EbookHTMLByte.lineFeed
        }
    }
}
private let ebookPaginatorLayoutBootstrapMarkup = Data(
    #"<style id="mnb-paginator-layout-bootstrap">html{display:none!important}</style>"#.utf8
)

func ebookHTMLDataWithInjectedResponseMetadata(
    _ htmlData: Data,
    baseURL: String,
    writingHint: EBookProcessedSectionWritingHint?,
    bodyAttributes: [String: String],
    presentation: EbookSectionPresentation? = nil,
    additionalHeadMarkup: Data? = nil,
    suppressesInitialPaginatorLayout: Bool = false
) -> Data {
    let validPresentation = EbookSectionPresentationPolicy.validated(presentation)
    var encodedBodyAttributes = validPresentation.map(
        EbookSectionPresentationPolicy.filteredBodyAttributes(from:)
    ) ?? [:]
    if let validPresentation {
        encodedBodyAttributes["data-mnb-presentation-schema-version"] = String(validPresentation.schemaVersion)
        encodedBodyAttributes["data-mnb-presentation-revision"] = validPresentation.revision
    }
    encodedBodyAttributes.merge(bodyAttributes) { _, responseValue in responseValue }
    if let writingHint {
        encodedBodyAttributes["data-mnb-writing-direction"] = writingHint.direction
        encodedBodyAttributes["data-mnb-writing-mode"] = writingHint.writingMode
        encodedBodyAttributes["data-mnb-foliate-writing-direction"] = writingHint.direction
        encodedBodyAttributes["data-mnb-foliate-writing-mode"] = writingHint.writingMode
    }
    var bodyAttributeBytes = Data()
    for (key, value) in encodedBodyAttributes.sorted(by: { $0.key < $1.key }) {
        if !bodyAttributeBytes.isEmpty {
            bodyAttributeBytes.append(EbookHTMLByte.space)
        }
        bodyAttributeBytes.append(contentsOf: key.utf8)
        bodyAttributeBytes.append(contentsOf: UTF8Arrays.attributeEqualsQuoteMark)
        appendEbookHTMLAttributeEscapedBytes(value, to: &bodyAttributeBytes)
        bodyAttributeBytes.append(EbookHTMLByte.doubleQuote)
    }
    var headPayload = Data("<base href=\"".utf8)
    appendEbookHTMLAttributeEscapedBytes(baseURL, to: &headPayload)
    headPayload.append(contentsOf: "\">".utf8)
    if suppressesInitialPaginatorLayout {
        // Foliate removes this after installing final column geometry, avoiding an
        // otherwise wasted whole-document layout in the source document's styles.
        headPayload.append(ebookPaginatorLayoutBootstrapMarkup)
    }
    if let additionalHeadMarkup {
        headPayload.append(additionalHeadMarkup)
    }
    let bodyStyleDeclarations = validPresentation.map(
        EbookSectionPresentationPolicy.styleDeclarations(from:)
    ) ?? ""
    let terminatedBodyStyleDeclarations = bodyStyleDeclarations.isEmpty
        ? ""
        : bodyStyleDeclarations + ";"
    var escapedBodyStyleDeclarations = Data()
    escapedBodyStyleDeclarations.reserveCapacity(terminatedBodyStyleDeclarations.utf8.count)
    appendEbookHTMLAttributeEscapedBytes(terminatedBodyStyleDeclarations, to: &escapedBodyStyleDeclarations)

    let authoritativeHTMLData = ebookHTMLDataRemovingBodyAttributes(
        named: Set(encodedBodyAttributes.keys.map { Array($0.lowercased().utf8) }),
        from: htmlData
    )
    let tags = ebookHTMLDocumentTagLocations(in: authoritativeHTMLData)
    var edits = [(range: Range<Int>, data: Data)]()
    if let headTagEnd = tags.headOpenTagEnd {
        edits.append((headTagEnd..<headTagEnd, headPayload))
    } else if let htmlTagEnd = tags.htmlOpenTagEnd {
        var head = Data("<head>".utf8)
        head.append(headPayload)
        head.append(Data("</head>".utf8))
        edits.append((htmlTagEnd..<htmlTagEnd, head))
    } else {
        var wrapped = Data("<!doctype html><html><head>".utf8)
        wrapped.append(headPayload)
        wrapped.append(Data("</head><body".utf8))
        if !escapedBodyStyleDeclarations.isEmpty {
            wrapped.append(Data(" style=\"".utf8))
            wrapped.append(contentsOf: escapedBodyStyleDeclarations)
            wrapped.append(EbookHTMLByte.doubleQuote)
        }
        if !bodyAttributeBytes.isEmpty {
            wrapped.append(EbookHTMLByte.space)
            wrapped.append(contentsOf: bodyAttributeBytes)
        }
        wrapped.append(EbookHTMLByte.greaterThan)
        wrapped.append(authoritativeHTMLData)
        wrapped.append(Data("</body></html>".utf8))
        return wrapped
    }
    if let bodyTagEnd = tags.bodyOpenTagEnd {
        let closingInsertionIndex = tags.bodyOpenTagClosingInsertionIndex ?? (bodyTagEnd - 1)
        var closingTagInsertion = Data()
        if !escapedBodyStyleDeclarations.isEmpty {
            switch tags.bodyStyleValueLocation {
            case let .quoted(styleValueStart, styleValueEnd):
                var styleSuffix = Data()
                if styleValueStart < styleValueEnd {
                    styleSuffix.append(EbookHTMLByte.semicolon)
                }
                styleSuffix.append(contentsOf: escapedBodyStyleDeclarations)
                edits.append((styleValueEnd..<styleValueEnd, styleSuffix))
            case let .unquoted(styleValueStart, styleValueEnd):
                var mergedStyle = Data([EbookHTMLByte.doubleQuote])
                mergedStyle.reserveCapacity(
                    (styleValueEnd - styleValueStart) + escapedBodyStyleDeclarations.count + 3
                )
                for byte in authoritativeHTMLData[styleValueStart..<styleValueEnd] {
                    if byte == EbookHTMLByte.doubleQuote {
                        mergedStyle.append(contentsOf: ebookHTMLEscapedDoubleQuote)
                    } else {
                        mergedStyle.append(byte)
                    }
                }
                mergedStyle.append(EbookHTMLByte.semicolon)
                mergedStyle.append(contentsOf: escapedBodyStyleDeclarations)
                mergedStyle.append(EbookHTMLByte.doubleQuote)
                edits.append((styleValueStart..<styleValueEnd, mergedStyle))
            case let .emptyValue(replaceRange):
                var quotedStyle = Data([EbookHTMLByte.doubleQuote])
                quotedStyle.append(contentsOf: escapedBodyStyleDeclarations)
                quotedStyle.append(EbookHTMLByte.doubleQuote)
                edits.append((replaceRange, quotedStyle))
            case let .booleanAttribute(insertionIndex):
                var assignedStyle = Data(UTF8Arrays.attributeEqualsQuoteMark)
                assignedStyle.append(contentsOf: escapedBodyStyleDeclarations)
                assignedStyle.append(EbookHTMLByte.doubleQuote)
                edits.append((insertionIndex..<insertionIndex, assignedStyle))
            case nil:
                closingTagInsertion.append(Data(" style=\"".utf8))
                closingTagInsertion.append(contentsOf: escapedBodyStyleDeclarations)
                closingTagInsertion.append(EbookHTMLByte.doubleQuote)
            }
        }
        if !bodyAttributeBytes.isEmpty {
            closingTagInsertion.append(EbookHTMLByte.space)
            closingTagInsertion.append(contentsOf: bodyAttributeBytes)
        }
        if !closingTagInsertion.isEmpty {
            edits.append((closingInsertionIndex..<closingInsertionIndex, closingTagInsertion))
        }
    }

    let sortedEdits = edits.enumerated().sorted {
        if $0.element.range.lowerBound != $1.element.range.lowerBound {
            return $0.element.range.lowerBound < $1.element.range.lowerBound
        }
        if $0.element.range.upperBound != $1.element.range.upperBound {
            return $0.element.range.upperBound < $1.element.range.upperBound
        }
        return $0.offset < $1.offset
    }
    var result = Data()
    let delta = sortedEdits.reduce(0) { $0 + $1.element.data.count - $1.element.range.count }
    result.reserveCapacity(max(0, authoritativeHTMLData.count + delta))
    var sourceIndex = 0
    for (_, edit) in sortedEdits {
        result.append(authoritativeHTMLData[sourceIndex..<edit.range.lowerBound])
        result.append(edit.data)
        sourceIndex = edit.range.upperBound
    }
    result.append(authoritativeHTMLData[sourceIndex...])
    return result
}

private func ebookHTMLDocumentTagLocations(in data: Data) -> EbookHTMLDocumentTagLocations {
    data.withUnsafeBytes { rawBuffer in
        let bytes = rawBuffer.bindMemory(to: UInt8.self)
        var locations = EbookHTMLDocumentTagLocations()
        var index = 0
        while index < bytes.count {
            guard bytes[index] == EbookHTMLByte.lessThan else {
                index += 1
                continue
            }
            let nameStart = index + 1
            guard nameStart < bytes.count else { break }

            if bytes[nameStart] == EbookHTMLByte.exclamation {
                if index + 3 < bytes.count,
                   bytes[index + 2] == EbookHTMLByte.hyphen,
                   bytes[index + 3] == EbookHTMLByte.hyphen {
                    index = ebookHTMLCommentEnd(in: bytes, startingAt: index)
                    continue
                }
                if ebookHTMLASCIIPrefixMatches(ebookCDATAOpenPrefix, in: bytes, startingAt: index) {
                    index = ebookHTMLCDATAEnd(in: bytes, startingAt: index)
                    continue
                }
                let doctypeEndCheckIndex = index + ebookDoctypeOpenPrefix.count
                let declarationEnd: Int?
                if ebookHTMLASCIIPrefixMatches(ebookDoctypeOpenPrefix, in: bytes, startingAt: index),
                   doctypeEndCheckIndex < bytes.count,
                   ebookHTMLTagBoundary(bytes[doctypeEndCheckIndex]) {
                    declarationEnd = ebookHTMLDoctypeEnd(in: bytes, startingAt: doctypeEndCheckIndex)
                } else {
                    declarationEnd = ebookHTMLSimpleTagEnd(in: bytes, startingAt: nameStart)
                }
                guard let declarationEnd else {
                    return locations
                }
                index = declarationEnd
                continue
            }

            if bytes[nameStart] == EbookHTMLByte.question {
                index = ebookHTMLProcessingInstructionEnd(in: bytes, startingAt: index)
                continue
            }

            if bytes[nameStart] == EbookHTMLByte.slash {
                guard let closeEnd = ebookHTMLSimpleTagEnd(in: bytes, startingAt: nameStart) else {
                    return locations
                }
                index = closeEnd
                continue
            }

            guard ebookHTMLIsASCIILetter(bytes[nameStart]) else {
                index += 1
                continue
            }

            guard let tagEnd = ebookHTMLOpenTagEnd(in: bytes, startingAt: nameStart) else {
                return locations
            }

            let rawTextTagName: [UInt8]?
            if ebookHTMLTagNameMatches(ebookScriptTagName, in: bytes, startingAt: nameStart) {
                rawTextTagName = ebookScriptTagName
            } else if ebookHTMLTagNameMatches(ebookStyleAttributeName, in: bytes, startingAt: nameStart) {
                rawTextTagName = ebookStyleAttributeName
            } else if ebookHTMLTagNameMatches(ebookTitleTagName, in: bytes, startingAt: nameStart) {
                rawTextTagName = ebookTitleTagName
            } else {
                rawTextTagName = nil
            }
            if let rawTextTagName {
                if ebookHTMLTagIsSelfClosing(
                    in: bytes,
                    attributesStart: nameStart + rawTextTagName.count,
                    tagEnd: tagEnd
                ) {
                    index = tagEnd
                    continue
                }
                guard let elementEnd = ebookHTMLRawTextElementEnd(
                    closingTagName: rawTextTagName,
                    in: bytes,
                    startingAt: tagEnd
                ) else {
                    return locations
                }
                index = elementEnd
                continue
            }

            let matchingTag: EbookHTMLDocumentTag?
            if locations.htmlOpenTagEnd == nil,
               ebookHTMLTagNameMatches(ebookHTMLTagName, in: bytes, startingAt: nameStart) {
                matchingTag = .html
            } else if locations.headOpenTagEnd == nil,
                      ebookHTMLTagNameMatches(ebookHeadTagName, in: bytes, startingAt: nameStart) {
                matchingTag = .head
            } else if locations.bodyOpenTagEnd == nil,
                      ebookHTMLTagNameMatches(ebookBodyTagName, in: bytes, startingAt: nameStart) {
                matchingTag = .body
            } else {
                matchingTag = nil
            }
            if let matchingTag {
                switch matchingTag {
                case .html:
                    locations.htmlOpenTagEnd = tagEnd
                case .head:
                    locations.headOpenTagEnd = tagEnd
                case .body:
                    locations.bodyOpenTagStart = index
                    locations.bodyOpenTagEnd = tagEnd
                    let attributesStart = nameStart + ebookBodyTagName.count
                    let styleValueLocation = ebookHTMLStyleValueLocation(
                        in: bytes,
                        attributesStart: attributesStart,
                        tagEnd: tagEnd
                    )
                    locations.bodyStyleValueLocation = styleValueLocation
                    locations.bodyOpenTagClosingInsertionIndex = ebookHTMLOpenTagClosingInsertionIndex(
                        in: bytes,
                        attributesStart: attributesStart,
                        tagEnd: tagEnd,
                        styleValueLocation: styleValueLocation
                    )
                }
                if locations.htmlOpenTagEnd != nil,
                   locations.headOpenTagEnd != nil,
                   locations.bodyOpenTagEnd != nil {
                    return locations
                }
            }
            index = tagEnd
        }
        return locations
    }
}

private func ebookHTMLDataRemovingBodyAttributes(
    named attributeNames: Set<[UInt8]>,
    from data: Data
) -> Data {
    guard !attributeNames.isEmpty else { return data }
    let locations = ebookHTMLDocumentTagLocations(in: data)
    guard let tagStart = locations.bodyOpenTagStart,
          let tagEnd = locations.bodyOpenTagEnd else {
        return data
    }

    let removalRanges: [Range<Int>] = data.withUnsafeBytes { rawBuffer in
        let bytes = rawBuffer.bindMemory(to: UInt8.self)
        let contentEnd = tagEnd - 1
        var ranges = [Range<Int>]()
        var index = tagStart + 1 + ebookBodyTagName.count
        while index < contentEnd {
            let whitespaceStart = index
            while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
                index += 1
            }
            guard index < contentEnd, bytes[index] != EbookHTMLByte.slash else { break }

            let nameStart = index
            while index < contentEnd,
                  !ebookHTMLAttributeWhitespace(bytes[index]),
                  bytes[index] != EbookHTMLByte.equals,
                  bytes[index] != EbookHTMLByte.slash,
                  bytes[index] != EbookHTMLByte.greaterThan {
                index += 1
            }
            let nameEnd = index
            guard nameStart < nameEnd else {
                index += 1
                continue
            }

            var valueCursor = index
            while valueCursor < contentEnd, ebookHTMLAttributeWhitespace(bytes[valueCursor]) {
                valueCursor += 1
            }
            var attributeEnd = nameEnd
            if valueCursor < contentEnd, bytes[valueCursor] == EbookHTMLByte.equals {
                valueCursor += 1
                while valueCursor < contentEnd, ebookHTMLAttributeWhitespace(bytes[valueCursor]) {
                    valueCursor += 1
                }
                if valueCursor < contentEnd {
                    let quote = bytes[valueCursor]
                    if quote == EbookHTMLByte.singleQuote || quote == EbookHTMLByte.doubleQuote {
                        valueCursor += 1
                        while valueCursor < contentEnd, bytes[valueCursor] != quote {
                            valueCursor += 1
                        }
                        if valueCursor < contentEnd { valueCursor += 1 }
                    } else {
                        while valueCursor < contentEnd,
                              !ebookHTMLAttributeWhitespace(bytes[valueCursor]),
                              bytes[valueCursor] != EbookHTMLByte.greaterThan {
                            if valueCursor == contentEnd - 1, bytes[valueCursor] == EbookHTMLByte.slash {
                                break
                            }
                            valueCursor += 1
                        }
                    }
                    attributeEnd = valueCursor
                } else {
                    attributeEnd = valueCursor
                }
            }

            let nameRange = nameStart..<nameEnd
            if attributeNames.contains(where: {
                ebookHTMLASCIIEquals($0, bytes: bytes, range: nameRange)
            }) {
                ranges.append(whitespaceStart..<attributeEnd)
            }
            index = max(attributeEnd, nameEnd)
        }
        return ranges
    }
    guard !removalRanges.isEmpty else { return data }

    var result = Data()
    result.reserveCapacity(data.count - removalRanges.reduce(0) { $0 + $1.count })
    var sourceIndex = 0
    for range in removalRanges {
        result.append(data[sourceIndex..<range.lowerBound])
        sourceIndex = range.upperBound
    }
    result.append(data[sourceIndex...])
    return result
}

private func ebookHTMLStyleValueLocation(
    in bytes: UnsafeBufferPointer<UInt8>,
    attributesStart: Int,
    tagEnd: Int
) -> EbookHTMLStyleValueLocation? {
    var index = attributesStart
    let contentEnd = tagEnd - 1
    while index < contentEnd {
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd, bytes[index] != EbookHTMLByte.slash else {
            index += 1
            continue
        }
        let nameStart = index
        while index < contentEnd,
              !ebookHTMLAttributeWhitespace(bytes[index]),
              bytes[index] != EbookHTMLByte.equals,
              bytes[index] != EbookHTMLByte.slash,
              bytes[index] != EbookHTMLByte.greaterThan {
            index += 1
        }
        let nameEnd = index
        guard nameStart < nameEnd else {
            index += 1
            continue
        }
        let isStyle = ebookHTMLASCIIEquals(ebookStyleAttributeName, bytes: bytes, range: nameStart..<nameEnd)
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd, bytes[index] == EbookHTMLByte.equals else {
            if isStyle {
                return .booleanAttribute(insertionIndex: nameEnd)
            }
            continue
        }
        index += 1
        let afterEquals = index
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd else {
            return isStyle ? .emptyValue(replaceRange: afterEquals..<contentEnd) : nil
        }
        let quote = bytes[index]
        if quote == EbookHTMLByte.singleQuote || quote == EbookHTMLByte.doubleQuote {
            index += 1
            let valueStart = index
            while index < contentEnd, bytes[index] != quote {
                index += 1
            }
            if isStyle, index < contentEnd {
                return .quoted(valueStart: valueStart, valueEnd: index)
            }
            index += index < contentEnd ? 1 : 0
        } else {
            let valueStart = index
            while index < contentEnd, !ebookHTMLAttributeWhitespace(bytes[index]) {
                if index == contentEnd - 1, bytes[index] == EbookHTMLByte.slash {
                    break
                }
                index += 1
            }
            if isStyle {
                if valueStart < index {
                    return .unquoted(valueStart: valueStart, valueEnd: index)
                }
                return .emptyValue(replaceRange: afterEquals..<index)
            }
        }
    }
    return nil
}

private func ebookHTMLOpenTagClosingInsertionIndex(
    in bytes: UnsafeBufferPointer<UInt8>,
    attributesStart: Int,
    tagEnd: Int,
    styleValueLocation: EbookHTMLStyleValueLocation?
) -> Int {
    let contentEnd = tagEnd - 1
    if contentEnd > attributesStart,
       bytes[contentEnd - 1] == EbookHTMLByte.slash {
        let styleStoppedBeforeTrailingSlash: Bool
        switch styleValueLocation {
        case let .unquoted(_, valueEnd):
            styleStoppedBeforeTrailingSlash = valueEnd == contentEnd - 1
        case let .emptyValue(replaceRange):
            styleStoppedBeforeTrailingSlash = replaceRange.upperBound == contentEnd - 1
        case .quoted, .booleanAttribute, nil:
            styleStoppedBeforeTrailingSlash = false
        }
        if styleStoppedBeforeTrailingSlash
            || ebookHTMLTagIsSelfClosing(in: bytes, attributesStart: attributesStart, tagEnd: tagEnd) {
            return contentEnd - 1
        }
    }
    return contentEnd
}

@inline(__always)
private func ebookHTMLIsASCIILetter(_ byte: UInt8) -> Bool {
    (byte >= EbookHTMLByte.uppercaseA && byte <= EbookHTMLByte.uppercaseZ)
        || (byte >= EbookHTMLByte.lowercaseA && byte <= EbookHTMLByte.lowercaseZ)
}

@inline(__always)
private func ebookHTMLASCIIPrefixMatches(
    _ expectedLowercased: [UInt8],
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Bool {
    guard start <= bytes.count - expectedLowercased.count else { return false }
    for offset in expectedLowercased.indices {
        if ebookLowercasedASCII(bytes[start + offset]) != expectedLowercased[offset] {
            return false
        }
    }
    return true
}

private func ebookHTMLCommentEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int {
    let bodyStart = start + 4
    if bodyStart < bytes.count, bytes[bodyStart] == EbookHTMLByte.greaterThan {
        return bodyStart + 1
    }
    if bodyStart + 1 < bytes.count,
       bytes[bodyStart] == EbookHTMLByte.hyphen,
       bytes[bodyStart + 1] == EbookHTMLByte.greaterThan {
        return bodyStart + 2
    }
    var cursor = bodyStart
    while cursor + 2 < bytes.count {
        if bytes[cursor] == EbookHTMLByte.hyphen,
           bytes[cursor + 1] == EbookHTMLByte.hyphen,
           bytes[cursor + 2] == EbookHTMLByte.greaterThan {
            return cursor + 3
        }
        cursor += 1
    }
    return bytes.count
}

private func ebookHTMLCDATAEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int {
    var cursor = start + ebookCDATAOpenPrefix.count
    while cursor + 2 < bytes.count {
        if bytes[cursor] == EbookHTMLByte.closeBracket,
           bytes[cursor + 1] == EbookHTMLByte.closeBracket,
           bytes[cursor + 2] == EbookHTMLByte.greaterThan {
            return cursor + 3
        }
        cursor += 1
    }
    return bytes.count
}

private func ebookHTMLProcessingInstructionEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int {
    var cursor = start + 2
    while cursor + 1 < bytes.count {
        if bytes[cursor] == EbookHTMLByte.question,
           bytes[cursor + 1] == EbookHTMLByte.greaterThan {
            return cursor + 2
        }
        cursor += 1
    }
    cursor = start + 2
    while cursor < bytes.count {
        if bytes[cursor] == EbookHTMLByte.greaterThan {
            return cursor + 1
        }
        cursor += 1
    }
    return bytes.count
}

private func ebookHTMLTagIsSelfClosing(
    in bytes: UnsafeBufferPointer<UInt8>,
    attributesStart: Int,
    tagEnd: Int
) -> Bool {
    guard tagEnd >= 2 else { return false }
    var tail = tagEnd - 2
    while tail >= attributesStart, ebookHTMLAttributeWhitespace(bytes[tail]) {
        tail -= 1
    }
    guard tail >= attributesStart, bytes[tail] == EbookHTMLByte.slash else {
        return false
    }
    var index = attributesStart
    let contentEnd = tagEnd - 1
    while index < contentEnd {
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd else { break }
        if bytes[index] == EbookHTMLByte.slash {
            var trailing = index + 1
            while trailing < contentEnd, ebookHTMLAttributeWhitespace(bytes[trailing]) {
                trailing += 1
            }
            if trailing == contentEnd {
                return true
            }
            index += 1
            continue
        }
        while index < contentEnd,
              !ebookHTMLAttributeWhitespace(bytes[index]),
              bytes[index] != EbookHTMLByte.equals,
              bytes[index] != EbookHTMLByte.slash {
            index += 1
        }
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd, bytes[index] == EbookHTMLByte.equals else {
            continue
        }
        index += 1
        while index < contentEnd, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < contentEnd else { break }
        let quote = bytes[index]
        if quote == EbookHTMLByte.singleQuote || quote == EbookHTMLByte.doubleQuote {
            index += 1
            while index < contentEnd, bytes[index] != quote {
                index += 1
            }
            if index < contentEnd { index += 1 }
        } else {
            while index < contentEnd, !ebookHTMLAttributeWhitespace(bytes[index]) {
                index += 1
            }
        }
    }
    return false
}

private func ebookHTMLRawTextElementEnd(
    closingTagName: [UInt8],
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int? {
    var index = start
    while index < bytes.count {
        guard bytes[index] == EbookHTMLByte.lessThan else {
            index += 1
            continue
        }
        let slashIndex = index + 1
        guard slashIndex < bytes.count, bytes[slashIndex] == EbookHTMLByte.slash else {
            index += 1
            continue
        }
        let nameStart = slashIndex + 1
        if ebookHTMLTagNameMatches(closingTagName, in: bytes, startingAt: nameStart) {
            var closeCursor = nameStart + closingTagName.count
            while closeCursor < bytes.count, bytes[closeCursor] != EbookHTMLByte.greaterThan {
                closeCursor += 1
            }
            return closeCursor < bytes.count ? closeCursor + 1 : nil
        }
        index += 1
    }
    return nil
}

@inline(__always)
private func ebookHTMLAttributeWhitespace(_ byte: UInt8) -> Bool {
    byte == EbookHTMLByte.space
        || byte == EbookHTMLByte.horizontalTab
        || byte == EbookHTMLByte.lineFeed
        || byte == EbookHTMLByte.formFeed
        || byte == EbookHTMLByte.carriageReturn
}

@inline(__always)
private func ebookHTMLASCIIEquals(
    _ expected: [UInt8],
    bytes: UnsafeBufferPointer<UInt8>,
    range: Range<Int>
) -> Bool {
    guard range.count == expected.count else { return false }
    for (offset, expectedByte) in expected.enumerated() {
        if ebookLowercasedASCII(bytes[range.lowerBound + offset]) != expectedByte {
            return false
        }
    }
    return true
}

@inline(__always)
private func ebookHTMLTagNameMatches(
    _ tagName: [UInt8],
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Bool {
    guard start <= bytes.count - tagName.count else { return false }
    for offset in tagName.indices {
        if ebookLowercasedASCII(bytes[start + offset]) != tagName[offset] {
            return false
        }
    }
    let boundaryIndex = start + tagName.count
    guard boundaryIndex < bytes.count else { return false }
    return ebookHTMLTagBoundary(bytes[boundaryIndex])
}

@inline(__always)
private func ebookLowercasedASCII(_ byte: UInt8) -> UInt8 {
    byte >= EbookHTMLByte.uppercaseA && byte <= EbookHTMLByte.uppercaseZ
        ? byte + EbookHTMLByte.lowercaseOffset
        : byte
}

@inline(__always)
private func ebookHTMLTagBoundary(_ byte: UInt8) -> Bool {
    byte == EbookHTMLByte.greaterThan
        || byte == EbookHTMLByte.slash
        || byte == EbookHTMLByte.space
        || byte == EbookHTMLByte.horizontalTab
        || byte == EbookHTMLByte.lineFeed
        || byte == EbookHTMLByte.formFeed
        || byte == EbookHTMLByte.carriageReturn
}

private func ebookHTMLSimpleTagEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int? {
    var index = start
    while index < bytes.count {
        if bytes[index] == EbookHTMLByte.greaterThan {
            return index + 1
        }
        index += 1
    }
    return nil
}

private func ebookHTMLDoctypeEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int? {
    var quote: UInt8?
    var index = start
    while index < bytes.count {
        let byte = bytes[index]
        if let activeQuote = quote {
            if byte == activeQuote {
                quote = nil
            }
        } else if byte == EbookHTMLByte.singleQuote || byte == EbookHTMLByte.doubleQuote {
            quote = byte
        } else if byte == EbookHTMLByte.greaterThan {
            return index + 1
        }
        index += 1
    }
    return nil
}

private func ebookHTMLOpenTagEnd(
    in bytes: UnsafeBufferPointer<UInt8>,
    startingAt start: Int
) -> Int? {
    var index = start
    while index < bytes.count {
        let byte = bytes[index]
        if byte == EbookHTMLByte.greaterThan {
            return index + 1
        }
        if ebookHTMLAttributeWhitespace(byte) || byte == EbookHTMLByte.slash {
            index += 1
            break
        }
        index += 1
    }

    while index < bytes.count {
        while index < bytes.count,
              ebookHTMLAttributeWhitespace(bytes[index]) || bytes[index] == EbookHTMLByte.slash {
            index += 1
        }
        guard index < bytes.count else { return nil }
        if bytes[index] == EbookHTMLByte.greaterThan {
            return index + 1
        }

        var nameLength = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == EbookHTMLByte.greaterThan {
                return index + 1
            }
            if ebookHTMLAttributeWhitespace(byte) || byte == EbookHTMLByte.slash {
                break
            }
            if byte == EbookHTMLByte.equals && nameLength > 0 {
                break
            }
            nameLength += 1
            index += 1
        }

        while index < bytes.count, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < bytes.count else { return nil }
        if bytes[index] == EbookHTMLByte.greaterThan {
            return index + 1
        }
        guard bytes[index] == EbookHTMLByte.equals else {
            continue
        }

        index += 1
        while index < bytes.count, ebookHTMLAttributeWhitespace(bytes[index]) {
            index += 1
        }
        guard index < bytes.count else { return nil }
        let valueStartByte = bytes[index]
        if valueStartByte == EbookHTMLByte.greaterThan {
            return index + 1
        }

        if valueStartByte == EbookHTMLByte.singleQuote || valueStartByte == EbookHTMLByte.doubleQuote {
            index += 1
            while index < bytes.count, bytes[index] != valueStartByte {
                index += 1
            }
            guard index < bytes.count else { return nil }
            index += 1
        } else {
            while index < bytes.count {
                let byte = bytes[index]
                if byte == EbookHTMLByte.greaterThan {
                    return index + 1
                }
                if ebookHTMLAttributeWhitespace(byte) {
                    index += 1
                    break
                }
                index += 1
            }
        }
    }
    return nil
}
