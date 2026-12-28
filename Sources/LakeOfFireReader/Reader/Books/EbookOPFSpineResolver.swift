import Foundation
import LakeOfFireContent
import SwiftUtilities

/// Resolves the initial EPUB spine section subpath from an OPF document and
/// optional saved restore locator (EPUB CFI or synthetic `mnb-loc-v1` locator).
public enum EbookOPFSpineResolver {
    public static func resolveInitialSectionSubpath(
        readEntry: (String) throws -> Data,
        packageDocumentPath: String,
        initialRestore: ReaderContentEbookInitialRestore?
    ) -> String? {
        let targetSpineIndex: Int?
        if let initialRestore {
            let trimmedCFI = initialRestore.cfi.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCFI.isEmpty {
                guard let parsedIndex = parseSpineIndex(fromEPUBCFI: trimmedCFI) else {
                    return nil
                }
                targetSpineIndex = parsedIndex
            } else if let fraction = initialRestore.fractionalCompletion, fraction > 0 {
                // Fraction-only restore without a CFI depends on layout/size weights;
                // let foliate-js resolve the target spine section accurately.
                return nil
            } else {
                targetSpineIndex = nil
            }
        } else {
            targetSpineIndex = nil
        }

        guard let opfData = try? readEntry(packageDocumentPath),
              let opfText = String(data: opfData, encoding: .utf8) else {
            return nil
        }
        // XML IDs are case- and spelling-sensitive, including Unicode normalization.
        guard let (manifestHrefByID, spineItems) = parseOPFManifestAndSpine(opfText, key: { Data($0.utf8) }),
              !spineItems.isEmpty else {
            return nil
        }
        let chosenIDRef: String
        if let targetSpineIndex {
            guard spineItems.indices.contains(targetSpineIndex) else { return nil }
            chosenIDRef = spineItems[targetSpineIndex].idref
        } else if let firstLinear = spineItems.first(where: { $0.isLinear }) {
            chosenIDRef = firstLinear.idref
        } else {
            chosenIDRef = spineItems[0].idref
        }
        guard let rawHref = manifestHrefByID[Data(chosenIDRef.utf8)], !rawHref.isEmpty else {
            return nil
        }
        let resolved = resolveOPFRelativeHref(rawHref, relativeTo: packageDocumentPath)
        return resolved.isEmpty ? nil : resolved
    }

    public static func parseSpineIndex(fromEPUBCFI cfi: String) -> Int? {
        let trimmed = cfi.trimmingCharacters(in: .whitespacesAndNewlines)
        // Synthetic Manabi restore locator: `mnb-loc-v1:<sectionIndex>:<localSectionIndex>:<rendererTotal>`
        if trimmed.hasPrefix("mnb-loc-v1:") {
            let payload = trimmed.dropFirst("mnb-loc-v1:".count)
            let parts = payload.split(separator: ":", omittingEmptySubsequences: false)
            // Match parseSyntheticRestoreLocator in the viewer. An invalid hint
            // must not start processing a different chapter before restoration.
            func coordinate(_ part: Substring) -> Int? {
                guard part.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(part), value <= 9_007_199_254_740_991 else { return nil }
                return value
            }
            guard parts.count == 3,
                  let sectionIndex = coordinate(parts[0]),
                  let localIndex = coordinate(parts[1]),
                  let rendererTotal = coordinate(parts[2]),
                  localIndex < rendererTotal else { return nil }
            return sectionIndex
        }
        // Standard EPUB CFI spine step: `epubcfi(/6/<2*(index+1)>...)`
        var cursor: String.Index
        if trimmed.hasPrefix("epubcfi(/6/") {
            cursor = trimmed.index(trimmed.startIndex, offsetBy: "epubcfi(/6/".count)
        } else if trimmed.hasPrefix("/6/") {
            cursor = trimmed.index(trimmed.startIndex, offsetBy: "/6/".count)
        } else {
            return nil
        }
        var stepValue = 0
        var digitCount = 0
        while cursor < trimmed.endIndex {
            let ch = trimmed[cursor]
            guard let ascii = ch.asciiValue, ascii >= 0x30, ascii <= 0x39 else { break }
            stepValue = stepValue * 10 + Int(ascii - 0x30)
            digitCount += 1
            if digitCount > 7 { return nil }
            cursor = trimmed.index(after: cursor)
        }
        guard digitCount > 0, stepValue >= 2, stepValue % 2 == 0 else { return nil }
        return (stepValue / 2) - 1
    }

    public static func parseOPFManifestAndSpine(
        _ opf: String
    ) -> (manifestHrefByID: [String: String], spineItems: [(idref: String, isLinear: Bool)])? {
        parseOPFManifestAndSpine(opf, key: { $0 })
    }

    private static func parseOPFManifestAndSpine<Key: Hashable>(
        _ opf: String, key: (String) -> Key
    ) -> (manifestHrefByID: [Key: String], spineItems: [(idref: String, isLinear: Bool)])? {
        var manifest = [Key: String]()
        var spine = [(idref: String, isLinear: Bool)]()
        var inManifest = false
        var inSpine = false
        var didFinishManifest = false
        var didFinishSpine = false
        let bytes = Array(opf.utf8)
        let count = bytes.count
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return (manifest, spine) }
            var i = 0
            while i < count {
                guard base[i] == 0x3C else { i &+= 1; continue } // '<'
                switch UTF8MarkupScanner.skipXMLComment(in: base, count: count, from: i) {
                case .skipped(let next):
                    i = next
                    continue
                case .unterminated:
                    return (manifest, spine)
                case .notPresent:
                    break
                }
                switch UTF8MarkupScanner.skipCDATA(in: base, count: count, from: i) {
                case .skipped(let next):
                    i = next
                    continue
                case .unterminated:
                    return (manifest, spine)
                case .notPresent:
                    break
                }
                switch UTF8MarkupScanner.skipProcessingInstruction(in: base, count: count, from: i) {
                case .skipped(let next):
                    i = next
                    continue
                case .unterminated:
                    return (manifest, spine)
                case .notPresent:
                    break
                }
                guard let tagEnd = UTF8MarkupScanner.scanTagEnd(
                    in: base, count: count, from: i &+ 1, failOnUnquotedLessThan: false
                ) else { break }
                var nameStart = i &+ 1
                let isClosing = nameStart < tagEnd && base[nameStart] == 0x2F // '/'
                if isClosing { nameStart &+= 1 }
                let isSelfClosing = !isClosing && tagEnd > nameStart && base[tagEnd &- 1] == 0x2F
                var nameEnd = nameStart
                while nameEnd < tagEnd {
                    let b = base[nameEnd]
                    if UTF8MarkupScanner.isHTMLWhitespace(b) || b == 0x2F { break }
                    nameEnd &+= 1
                }
                // Strip optional XML namespace prefix (e.g., `opf:manifest` -> `manifest`).
                var localNameStart = nameStart
                var scan = nameStart
                while scan < nameEnd {
                    if base[scan] == 0x3A { localNameStart = scan &+ 1 } // ':'
                    scan &+= 1
                }
                let tagName = String(decoding: bytes[localNameStart..<nameEnd], as: UTF8.self).lowercased()
                if tagName == "manifest" {
                    if isSelfClosing || isClosing {
                        inManifest = false
                        didFinishManifest = true
                        if didFinishSpine { break }
                    } else {
                        inManifest = true
                    }
                } else if tagName == "spine" {
                    if isSelfClosing || isClosing {
                        inSpine = false
                        didFinishSpine = true
                        if didFinishManifest { break }
                    } else {
                        inSpine = true
                    }
                } else if !isClosing && inManifest && tagName == "item" {
                    if let id = extractXMLAttribute("id", in: bytes, from: nameEnd, to: tagEnd),
                       let href = extractXMLAttribute("href", in: bytes, from: nameEnd, to: tagEnd) {
                        guard manifest.updateValue(href, forKey: key(id)) == nil else { return nil }
                    }
                } else if !isClosing && inSpine && tagName == "itemref" {
                    if let idref = extractXMLAttribute("idref", in: bytes, from: nameEnd, to: tagEnd) {
                        let linear = extractXMLAttribute("linear", in: bytes, from: nameEnd, to: tagEnd)?.lowercased()
                        spine.append((idref: idref, isLinear: linear != "no"))
                    }
                }
                i = tagEnd &+ 1
            }
            return (manifest, spine)
        }
    }

    private static func extractXMLAttribute(
        _ name: String,
        in bytes: [UInt8],
        from start: Int,
        to end: Int
    ) -> String? {
        let needle = Array(name.utf8)
        let needleCount = needle.count
        var cursor = start
        while cursor < end {
            while cursor < end && (UTF8MarkupScanner.isHTMLWhitespace(bytes[cursor]) || bytes[cursor] == 0x2F) {
                cursor &+= 1
            }
            if cursor >= end { break }
            let attrNameStart = cursor
            while cursor < end && bytes[cursor] != 0x3D && !UTF8MarkupScanner.isHTMLWhitespace(bytes[cursor]) && bytes[cursor] != 0x2F {
                cursor &+= 1
            }
            let attrNameLen = cursor - attrNameStart
            while cursor < end && UTF8MarkupScanner.isHTMLWhitespace(bytes[cursor]) {
                cursor &+= 1
            }
            guard cursor < end, bytes[cursor] == 0x3D else { continue }
            cursor &+= 1
            while cursor < end && UTF8MarkupScanner.isHTMLWhitespace(bytes[cursor]) {
                cursor &+= 1
            }
            guard cursor < end, bytes[cursor] == 0x22 || bytes[cursor] == 0x27 else { continue }
            let quote = bytes[cursor]
            cursor &+= 1
            let valStart = cursor
            while cursor < end && bytes[cursor] != quote { cursor &+= 1 }
            let valEnd = cursor
            if cursor < end { cursor &+= 1 }
            if attrNameLen == needleCount {
                var matched = true
                for k in 0..<needleCount {
                    if UTF8MarkupScanner.lowerASCII(bytes[attrNameStart &+ k]) != needle[k] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return decodeXMLAttributeValue(bytes[valStart..<valEnd])
                }
            }
        }
        return nil
    }

    private static func decodeXMLAttributeValue(_ slice: ArraySlice<UInt8>) -> String {
        guard slice.contains(0x26) else { // '&'
            return String(decoding: slice, as: UTF8.self)
        }
        var output = [UInt8]()
        output.reserveCapacity(slice.count)
        slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let count = buf.count
            var i = 0
            while i < count {
                if base[i] == 0x26,
                   let nextIndex = UTF8MarkupScanner.decodeEntityUTF8(
                       in: base,
                       count: count,
                       from: i,
                       includeNBSP: false,
                       rejectC1Controls: false,
                       stopOnLessThan: false,
                       appendByte: { output.append($0) }
                   ) {
                    i = nextIndex
                    continue
                }
                output.append(base[i])
                i &+= 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    public static func resolveOPFRelativeHref(
        _ rawHref: String,
        relativeTo packageDocumentPath: String
    ) -> String {
        let strippedFragment = rawHref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? Substring(rawHref)
        let strippedQuery = strippedFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? strippedFragment
        var parts = [String]()
        func appendNormalizedComponents<S: StringProtocol>(_ path: S, decodePercentEncoding: Bool) {
            for component in path.split(separator: "/", omittingEmptySubsequences: true) {
                if component == "." { continue }
                if component == ".." {
                    if !parts.isEmpty { parts.removeLast() }
                } else {
                    let rawComponent = String(component)
                    parts.append(
                        decodePercentEncoding
                            ? (rawComponent.removingPercentEncoding ?? rawComponent)
                            : rawComponent
                    )
                }
            }
        }
        if !strippedQuery.hasPrefix("/"),
           let lastSlash = packageDocumentPath.lastIndex(of: "/") {
            appendNormalizedComponents(packageDocumentPath[..<lastSlash], decodePercentEncoding: false)
        }
        appendNormalizedComponents(strippedQuery, decodePercentEncoding: true)
        return parts.joined(separator: "/")
    }
}
