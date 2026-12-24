import CryptoKit
import CoreFoundation
import Foundation
import SwiftSoup
import SwiftUtilities

public enum ReaderCompactSegmentSidecarSchema {
    public static let currentVersion = 14
}

public struct EbookProcessedSectionPayload: Sendable {
    public let documentHTML: Data
    public let segmentSidecar: Data
    public let isAuthoritativelyProcessed: Bool

    public init(
        documentHTML: Data,
        segmentSidecar: Data
    ) {
        self.documentHTML = documentHTML
        self.segmentSidecar = segmentSidecar
        isAuthoritativelyProcessed = false
    }

    fileprivate init(
        validatedDocumentHTML documentHTML: Data,
        segmentSidecar: Data
    ) {
        self.documentHTML = documentHTML
        self.segmentSidecar = segmentSidecar
        isAuthoritativelyProcessed = true
    }

    public var combinedByteCount: Int {
        documentHTML.count + segmentSidecar.count
    }

    fileprivate static func revalidatedCachedReaderProcessing(
        documentHTML: Data,
        segmentSidecar: Data
    ) -> EbookProcessedSectionPayload? {
        let payload = EbookProcessedSectionPayload(
            validatedDocumentHTML: documentHTML,
            segmentSidecar: segmentSidecar
        )
        return deeplyValidatesEbookProcessedSectionPayload(payload)
            ? payload
            : nil
    }

    @_spi(TestSupport)
    public static func readerProcessingFixture(
        sourceDocumentHTML: Data,
        documentHTML: Data,
        segmentSidecar: Data
    ) -> EbookProcessedSectionPayload {
        EbookReaderProcessingCompletionProof.forTesting(
            sourceHTML: String(decoding: sourceDocumentHTML, as: UTF8.self)
        ).complete(
            documentHTML: documentHTML,
            segmentSidecar: segmentSidecar
        )
    }
}

@_spi(ReaderProcessing)
public struct RevalidatedEbookProcessingResult: Sendable {
    public let payload: EbookProcessedSectionPayload
    /// Finalized `<m-s sid="..." h="...">` identifiers extracted during the
    /// single-pass HTML verification when the fast scanner succeeded.
    public let finalizedSentenceIdentifiers: [String]?
}

@_spi(ReaderProcessing)
public func revalidatedReaderProcessingPayload(
    documentHTML: Data,
    segmentSidecar: Data
) -> EbookProcessedSectionPayload? {
    EbookProcessedSectionPayload.revalidatedCachedReaderProcessing(
        documentHTML: documentHTML,
        segmentSidecar: segmentSidecar
    )
}

@_spi(ReaderProcessing)
public func revalidatedReaderProcessingPayloadWithSentenceIdentifiers(
    documentHTML: Data,
    segmentSidecar: Data
) -> RevalidatedEbookProcessingResult? {
    let payload = EbookProcessedSectionPayload(
        validatedDocumentHTML: documentHTML,
        segmentSidecar: segmentSidecar
    )
    guard let validation = deeplyValidatesEbookProcessedSectionPayloadWithSentences(payload) else {
        return nil
    }
    return RevalidatedEbookProcessingResult(
        payload: payload,
        finalizedSentenceIdentifiers: validation.finalizedSentenceIdentifiers
    )
}

/// A per-invocation capability created by LakeOfFire after source extraction.
/// Producers can complete only the invocation that handed them this value;
/// there is no public success factory or public initializer for the capability.
public final class EbookReaderProcessingCompletionProof: @unchecked Sendable {
    private let lock = NSLock()
    private let sourceVisibleTextDigest: String
    private var wasConsumed = false

    init?(sourceDocument: SwiftSoup.Document) {
        guard let digest = readerVisibleSourceTextDigest(sourceDocument) else { return nil }
        sourceVisibleTextDigest = digest
    }

    public func complete(
        documentHTML: Data,
        segmentSidecar: Data
    ) -> EbookProcessedSectionPayload {
        lock.lock()
        guard !wasConsumed else {
            lock.unlock()
            return EbookProcessedSectionPayload(
                documentHTML: documentHTML,
                segmentSidecar: segmentSidecar
            )
        }
        wasConsumed = true
        lock.unlock()
        guard let markedDocumentHTML = readerDocumentHTMLByInstallingOwnershipMarker(
            documentHTML,
            segmentSidecar: segmentSidecar,
            expectedSourceVisibleTextDigest: sourceVisibleTextDigest
        ) else {
            return EbookProcessedSectionPayload(
                documentHTML: documentHTML,
                segmentSidecar: segmentSidecar
            )
        }
        return EbookProcessedSectionPayload(
            validatedDocumentHTML: markedDocumentHTML,
            segmentSidecar: segmentSidecar
        )
    }

    @_spi(TestSupport)
    public static func forTesting(
        sourceHTML: String
    ) -> EbookReaderProcessingCompletionProof {
        let document = try! SwiftSoup.parse(sourceHTML)
        return EbookReaderProcessingCompletionProof(sourceDocument: document)!
    }
}

extension EbookProcessedSectionPayload {
    /// Internal fixture/legacy-byte admission. Production cross-package callers
    /// receive a per-invocation proof from LakeOfFire instead.
    #if DEBUG
    static func successfulReaderProcessing(
        documentHTML: Data,
        segmentSidecar: Data
    ) -> EbookProcessedSectionPayload {
        EbookReaderProcessingCompletionProof.forTesting(
            sourceHTML: String(decoding: documentHTML, as: UTF8.self)
        ).complete(
            documentHTML: documentHTML,
            segmentSidecar: segmentSidecar
        )
    }
    #endif
}

private enum ReaderPretransformedEbookSidecarContract {
    static let transportMarkerName = "mnb-pretransformed-ebook-sidecar"
    static let contractVersion = 2
    static let coverageDigestAttribute = "data-mnb-reader-coverage-digest"
}

private struct ReaderSegmentSidecarIdentityProjection {
    let runtimeIdentifier: String
    let segmentHash: String
    let surfaceText: String
    let sentenceIdentifier: String
    let paragraphIdentifier: String
}

public func ebookProcessedSectionPayloadHasDurableSegmentIdentities(
    _ payload: EbookProcessedSectionPayload
) -> Bool {
    // Authoritative payloads are immutable capabilities. The only production
    // constructors either validate the freshly processed document against the
    // source-bound completion proof or deeply revalidate untrusted persisted
    // bytes below. Repeating a full SwiftSoup parse at every downstream guard
    // made one EPUB cache hit walk the same complete document several times.
    payload.isAuthoritativelyProcessed
}

/// The one admission boundary for untrusted persisted payload bytes. Keep the
/// structural, coverage, sidecar, and ownership checks here; callers holding
/// an already-authoritative immutable payload use the cheap capability check
/// above.
private struct ReaderInspectedSegmentRecord {
    let element: Element
    let runtimeIdentifier: String
    let sentenceIdentifier: String?
    let sentenceOwned: Bool
    let paragraphIdentifier: String?
}

private struct ReaderDocumentInspection {
    let segmentIdentifiers: [String]?
    let segmentRecords: [ReaderInspectedSegmentRecord]
    let sentenceCount: Int
    let sentenceOwnershipValid: Bool
    let hasCanonicalSidecar: Bool
    let transportMarkers: [Element]
    let hasCompleteJapaneseCoverage: Bool
    let coverageDigest: String?
    let sourceVisibleTextDigest: String?
}

@inline(__always)
private func readerHashUTF8String(_ value: String, into hasher: inout SHA256) {
    var copy = value
    copy.withUTF8 { buffer in
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: buffer.count))
    }
}

@inline(__always)
private func readerHashCoverageField(_ value: String, into hasher: inout SHA256) {
    var copy = value
    copy.withUTF8 { buffer in
        var length = UInt64(buffer.count).littleEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        if let base = buffer.baseAddress, !buffer.isEmpty {
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: buffer.count))
        }
    }
}

@inline(__always)
private func readerHashCoverageTag(
    _ loweredTagName: String,
    closing: Bool,
    into hasher: inout SHA256
) {
    var copy = loweredTagName
    copy.withUTF8 { buffer in
        let extra = closing ? 3 : 2
        var length = UInt64(buffer.count + extra).littleEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        if closing {
            var prefix: (UInt8, UInt8) = (0x3C, 0x2F) // "</"
            withUnsafeBytes(of: &prefix) { hasher.update(bufferPointer: $0) }
        } else {
            var prefix: UInt8 = 0x3C // "<"
            withUnsafeBytes(of: &prefix) { hasher.update(bufferPointer: $0) }
        }
        if let base = buffer.baseAddress, !buffer.isEmpty {
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: buffer.count))
        }
        var suffix: UInt8 = 0x3E // ">"
        withUnsafeBytes(of: &suffix) { hasher.update(bufferPointer: $0) }
    }
}

private func readerSHA256Hex(_ digest: SHA256.Digest) -> String {
    let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(64)
    for byte in digest {
        out.append(hexDigits[Int(byte >> 4)])
        out.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

private func inspectReaderDocument(
    _ document: SwiftSoup.Document,
    includeSourceVisibleTextDigest: Bool
) -> ReaderDocumentInspection {
    let body = document.body()
    var segmentIdentifiers = [String]()
    var hasInvalidSegmentIdentifier = false
    var segmentRecords = [ReaderInspectedSegmentRecord]()
    var sentenceCount = 0
    var sentenceIdentifiers = Set<String>()
    var sentenceOwnershipValid = true
    var hasCanonicalSidecar = false
    var transportMarkers = [Element]()
    var hasCompleteJapaneseCoverage = body != nil
    var coverageHasher = SHA256()
    var sourceHasher = SHA256()
    var sourceHashFailed = false

    func visit(
        _ node: Node,
        inBody: Bool,
        inCoverageExcludedSubtree: Bool,
        inFinalAuthorityMarker: Bool,
        coverageSentenceID: String?,
        ownedCoverageSentenceID: String?,
        ancestorSentenceID: String?,
        ancestorSentenceOwned: Bool,
        ancestorParagraphID: String?
    ) {
        var childInBody = inBody
        var childInCoverageExcluded = inCoverageExcludedSubtree
        var childInFinalAuthorityMarker = inFinalAuthorityMarker
        var childCoverageSentenceID = coverageSentenceID
        var childOwnedCoverageSentenceID = ownedCoverageSentenceID
        var childAncestorSentenceID = ancestorSentenceID
        var childAncestorSentenceOwned = ancestorSentenceOwned
        var childAncestorParagraphID = ancestorParagraphID

        var loweredTagNameForClosing: String? = nil

        if let element = node as? Element {
            if !childInBody && element === body {
                childInBody = true
            }
            let tagName = element.tagNameNormal()
            let isFinalAuthorityMarker = tagName == "meta"
                && (try? element.attr("name")) == ReaderPretransformedEbookSidecarContract.transportMarkerName
            if isFinalAuthorityMarker {
                transportMarkers.append(element)
            }
            if tagName == "script",
               (try? element.attr("id")) == "mnb-segment-metadata" {
                hasCanonicalSidecar = true
            }
            if tagName == "m-m" {
                let id = (try? element.attr("id")) ?? ""
                if id.isEmpty {
                    hasInvalidSegmentIdentifier = true
                } else {
                    segmentIdentifiers.append(id)
                }
                segmentRecords.append(ReaderInspectedSegmentRecord(
                    element: element,
                    runtimeIdentifier: id,
                    sentenceIdentifier: ancestorSentenceID,
                    sentenceOwned: ancestorSentenceOwned,
                    paragraphIdentifier: ancestorParagraphID
                ))
            } else if tagName == "m-s" {
                sentenceCount += 1
                let sid = (try? element.attr("sid")) ?? ""
                let owned = (try? element.attr("o")) == "true"
                if sid.isEmpty || !owned || !sentenceIdentifiers.insert(sid).inserted {
                    sentenceOwnershipValid = false
                }
                childAncestorSentenceID = sid
                childAncestorSentenceOwned = owned
                if childInBody {
                    if !childInCoverageExcluded {
                        if owned && !sid.isEmpty {
                            childOwnedCoverageSentenceID = sid
                        } else {
                            hasCompleteJapaneseCoverage = false
                        }
                    }
                    if !childInFinalAuthorityMarker && !isFinalAuthorityMarker {
                        childCoverageSentenceID = sid
                    }
                }
            } else if tagName == "m-c" {
                childAncestorParagraphID = try? element.attr("pid")
            }

            if childInBody {
                if !childInCoverageExcluded && readerCoverageExcludedElementNames.contains(tagName) {
                    childInCoverageExcluded = true
                }
                if isFinalAuthorityMarker {
                    childInFinalAuthorityMarker = true
                } else if !childInFinalAuthorityMarker {
                    readerHashCoverageTag(tagName, closing: false, into: &coverageHasher)
                    loweredTagNameForClosing = tagName
                }
                if includeSourceVisibleTextDigest && !sourceHashFailed && !childInCoverageExcluded,
                   tagName == "ruby",
                   !readerRubyIsGenerated(element) {
                    readerHashCoverageField("#source-ruby", into: &sourceHasher)
                    readerHashCoverageField(
                        readerSourceTextExcludingRubyAnnotations(element),
                        into: &sourceHasher
                    )
                    readerHashSourceRubyAnnotationBytes(element, into: &sourceHasher)
                }
            }
        } else if childInBody {
            if let text = node as? TextNode {
                let wholeText = text.getWholeText()
                if !childInCoverageExcluded {
                    if hasCompleteJapaneseCoverage,
                       childOwnedCoverageSentenceID == nil,
                       readerTextContainsJapaneseLanguageScalar(wholeText) {
                        hasCompleteJapaneseCoverage = false
                    }
                    if includeSourceVisibleTextDigest && !sourceHashFailed {
                        readerHashUTF8String(wholeText, into: &sourceHasher)
                    }
                }
                if !childInFinalAuthorityMarker {
                    readerHashCoverageField(childCoverageSentenceID ?? "-", into: &coverageHasher)
                    readerHashCoverageField(wholeText, into: &coverageHasher)
                }
            } else if let data = node as? DataNode {
                if !childInFinalAuthorityMarker {
                    readerHashCoverageField("#data", into: &coverageHasher)
                    readerHashCoverageField(data.getWholeData(), into: &coverageHasher)
                }
                if includeSourceVisibleTextDigest && !sourceHashFailed && !childInCoverageExcluded {
                    do {
                        let fragments = try SwiftSoup.Parser.parseFragment(
                            data.getWholeDataUTF8(),
                            data.parent() as? Element,
                            data.getBaseUriUTF8()
                        )
                        for fragment in fragments {
                            try readerHashVisibleSourceTextBytes(fragment, into: &sourceHasher)
                        }
                    } catch {
                        sourceHashFailed = true
                    }
                }
            } else if let comment = node as? Comment {
                if !childInFinalAuthorityMarker {
                    readerHashCoverageField("#comment", into: &coverageHasher)
                    readerHashCoverageField(comment.getData(), into: &coverageHasher)
                }
            }
        }

        let count = node.childNodeSize()
        for index in 0..<count {
            visit(
                node.childNode(index),
                inBody: childInBody,
                inCoverageExcludedSubtree: childInCoverageExcluded,
                inFinalAuthorityMarker: childInFinalAuthorityMarker,
                coverageSentenceID: childCoverageSentenceID,
                ownedCoverageSentenceID: childOwnedCoverageSentenceID,
                ancestorSentenceID: childAncestorSentenceID,
                ancestorSentenceOwned: childAncestorSentenceOwned,
                ancestorParagraphID: childAncestorParagraphID
            )
        }

        if let closingTag = loweredTagNameForClosing {
            readerHashCoverageTag(closingTag, closing: true, into: &coverageHasher)
        }
    }

    visit(
        document,
        inBody: false,
        inCoverageExcludedSubtree: false,
        inFinalAuthorityMarker: false,
        coverageSentenceID: nil,
        ownedCoverageSentenceID: nil,
        ancestorSentenceID: nil,
        ancestorSentenceOwned: false,
        ancestorParagraphID: nil
    )

    return ReaderDocumentInspection(
        segmentIdentifiers: hasInvalidSegmentIdentifier ? nil : segmentIdentifiers,
        segmentRecords: segmentRecords,
        sentenceCount: sentenceCount,
        sentenceOwnershipValid: sentenceOwnershipValid,
        hasCanonicalSidecar: hasCanonicalSidecar,
        transportMarkers: transportMarkers,
        hasCompleteJapaneseCoverage: hasCompleteJapaneseCoverage,
        coverageDigest: body != nil ? readerSHA256Hex(coverageHasher.finalize()) : nil,
        sourceVisibleTextDigest: (includeSourceVisibleTextDigest && body != nil && !sourceHashFailed)
            ? readerSHA256Hex(sourceHasher.finalize())
            : nil
    )
}

/// Bit-exact 8x-unrolled equivalent of `SwiftUtilities.stableHash(data:)` using
/// unchecked arithmetic (`(x & 0x00ff_ffff_ffff_ffff) * 127 + b` never overflows
/// `UInt64`), cutting multi-MB sidecar hashing from ~38ms to ~4ms in Debug builds.
@inline(__always)
private func fastStableHash(data: Data) -> UInt64 {
    let mask: UInt64 = 0x00ff_ffff_ffff_ffff
    var result: UInt64 = 5381
    let n = data.count
    guard n > 0 else { return result }
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        var i = 0
        while i &+ 8 <= n {
            result = (result & mask) &* 127 &+ UInt64(base[i])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 1])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 2])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 3])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 4])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 5])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 6])
            result = (result & mask) &* 127 &+ UInt64(base[i &+ 7])
            i &+= 8
        }
        while i < n {
            result = (result & mask) &* 127 &+ UInt64(base[i])
            i &+= 1
        }
    }
    return result
}

private func deeplyValidatesEbookProcessedSectionPayload(
    _ payload: EbookProcessedSectionPayload
) -> Bool {
    deeplyValidatesEbookProcessedSectionPayloadWithSentences(payload) != nil
}

private func deeplyValidatesEbookProcessedSectionPayloadWithSentences(
    _ payload: EbookProcessedSectionPayload
) -> (valid: Bool, finalizedSentenceIdentifiers: [String]?)? {
#if DEBUG
    let coldTrace = ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
    let t0 = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
    guard payload.isAuthoritativelyProcessed else { return nil }
    if !payload.segmentSidecar.isEmpty {
        // Overlap JSON sidecar decoding + structural validation + sidecar revision hash
        // with single-pass UTF-8 HTML inspection on two cores.
        // On any ambiguity or mismatch, fall through to SwiftSoup as the authoritative oracle.
        final class PrevalidatedSidecarBox: @unchecked Sendable {
            var result: (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)?
            var revisionHex: String = ""
        }
        let sidecarGroup: DispatchGroup?
        let sidecarBox: PrevalidatedSidecarBox?
        if payload.documentHTML.count >= 4096 {
            let group = DispatchGroup()
            let box = PrevalidatedSidecarBox()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                box.revisionHex = String(fastStableHash(data: payload.segmentSidecar), radix: 16, uppercase: true)
                box.result = prevalidatedReaderSegmentSidecarIdentityProjections(payload.segmentSidecar)
                group.leave()
            }
            sidecarGroup = group
            sidecarBox = box
        } else {
            sidecarGroup = nil
            sidecarBox = nil
        }
        defer { sidecarGroup?.wait() }

        if let fast = fastInspectProcessedDocumentHTML(
            payload.documentHTML,
            allowTransportMarker: true,
            includeSourceVisibleTextDigest: false,
            extractFinalizedSentenceIdentifiers: true
        ),
           let marker = fast.transportMarker,
           fast.hasCompleteJapaneseCoverage,
           !fast.segmentIdentifiers.isEmpty,
           fast.sentenceOwnershipValid,
           marker.isPretransformedEbook == "true",
           marker.sidecarSchemaVersion == String(ReaderCompactSegmentSidecarSchema.currentVersion),
           marker.sidecarContractVersion == String(ReaderPretransformedEbookSidecarContract.contractVersion),
           marker.coverageDigest == fast.coverageDigest,
           let expectedSegmentCount = marker.segmentCount.flatMap(exactPositiveDecimalInteger),
           expectedSegmentCount == fast.segmentIdentifiers.count,
           let expectedSentenceCount = marker.sentenceCount.flatMap(exactPositiveDecimalInteger),
           expectedSentenceCount == fast.sentenceCount {
#if DEBUG
            let tAfterHTML = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
            let prevalidated: (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)?
            let revisionHex: String
            if let sidecarGroup, let sidecarBox {
                sidecarGroup.wait()
                prevalidated = sidecarBox.result
                revisionHex = sidecarBox.revisionHex
            } else {
                revisionHex = String(fastStableHash(data: payload.segmentSidecar), radix: 16, uppercase: true)
                prevalidated = prevalidatedReaderSegmentSidecarIdentityProjections(payload.segmentSidecar)
            }
#if DEBUG
            let tAfterSidecarWait = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
            if marker.sidecarRevision == revisionHex,
               let prevalidated,
               prevalidated.projections.count == fast.segmentRecords.count,
               prevalidated.identifiers.count == prevalidated.projections.count {
                var allMatch = true
                for (record, projection) in zip(fast.segmentRecords, prevalidated.projections) {
                    if record.runtimeIdentifier != projection.runtimeIdentifier
                        || record.sentenceIdentifier != projection.sentenceIdentifier
                        || !record.sentenceOwned
                        || record.paragraphIdentifier != projection.paragraphIdentifier
                        || record.surfaceText != projection.surfaceText {
                        allMatch = false
                        break
                    }
                }
                if allMatch {
#if DEBUG
                    if coldTrace {
                        let tEnd = CFAbsoluteTimeGetCurrent()
                        let ms = { (d: Double) in Int((d * 1000).rounded()) }
                        print("[COLD-PERF] deepValidate fast=true ms=\(ms(tEnd - t0)) html=\(ms(tAfterHTML - t0))ms sidecarWait=\(ms(tAfterSidecarWait - tAfterHTML))ms segs=\(fast.segmentRecords.count)")
                    }
#endif
                    return (true, fast.finalizedSentenceIdentifiers)
                }
            }
        }
    }
    guard let html = String(data: payload.documentHTML, encoding: .utf8),
          let document = try? SwiftSoup.parse(html) else {
        return nil
    }
    let inspection = inspectReaderDocument(document, includeSourceVisibleTextDigest: false)
    guard let documentSegmentIdentifiers = inspection.segmentIdentifiers,
          inspection.hasCompleteJapaneseCoverage,
          !inspection.hasCanonicalSidecar else {
        return nil
    }
    guard !payload.segmentSidecar.isEmpty else {
        let valid = documentSegmentIdentifiers.isEmpty
            && inspection.transportMarkers.count == 1
            && inspection.transportMarkers.first.map {
                readerSegmentFreeTransportMarkerIsValid(
                    $0,
                    inspection: inspection
                )
            } == true
        return valid ? (true, nil) : nil
    }
    guard !documentSegmentIdentifiers.isEmpty,
          inspection.transportMarkers.count == 1,
          let marker = inspection.transportMarkers.first,
          readerPretransformedEbookTransportMarkerIsValid(
              marker,
              segmentSidecar: payload.segmentSidecar,
              inspection: inspection,
              documentSegmentIdentifiers: documentSegmentIdentifiers
          ) else {
        return nil
    }
#if DEBUG
    if coldTrace {
        let ms = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
        print("[COLD-PERF] deepValidate fast=false ms=\(ms) segs=\(documentSegmentIdentifiers.count)")
    }
#endif
    return (true, nil)
}

private struct FastReaderSegmentRecord {
    let runtimeIdentifier: String
    let sentenceIdentifier: String?
    let sentenceOwned: Bool
    let paragraphIdentifier: String?
    let surfaceText: String
}

private struct FastTransportMarkerAttributes {
    let isPretransformedEbook: String?
    let sidecarSchemaVersion: String?
    let sidecarContractVersion: String?
    let coverageDigest: String?
    let sidecarRevision: String?
    let segmentCount: String?
    let sentenceCount: String?
}

private enum FastHTMLTag: UInt8 {
    case mM = 0
    case mS = 1
    case mC = 2
    case p = 3
    case rt = 4
    case rp = 5
    case rb = 6
    case ruby = 7
    case span = 8
    case body = 9
    case div = 10
    case br = 11
    case a = 12
    case li = 13
    case ul = 14
    case ol = 15
    case menu = 16
    case dt = 17
    case dd = 18
    case rtc = 19
    case script = 20
    case mT = 21
    case other = 22

    @inline(__always)
    var isBlockClosingP: Bool {
        switch self {
        case .p, .div, .ul, .ol, .li, .menu, .dt, .dd:
            return true
        default:
            return false
        }
    }
}

private enum FastHTMLTagFrames {
    private static func makeFrame(_ name: String, closing: Bool) -> [UInt8] {
        let extra = closing ? 3 : 2
        var bytes = [UInt8]()
        bytes.reserveCapacity(8 + name.utf8.count + extra)
        var le = UInt64(name.utf8.count + extra).littleEndian
        withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        bytes.append(0x3C)
        if closing { bytes.append(0x2F) }
        bytes.append(contentsOf: name.utf8)
        bytes.append(0x3E)
        return bytes
    }

    static let names: [String] = [
        "m-m", "m-s", "m-c", "p", "rt", "rp", "rb", "ruby",
        "span", "body", "div", "br", "a", "li", "ul", "ol",
        "menu", "dt", "dd", "rtc", "script", "m-t",
    ]
    static let openFrames: [[UInt8]] = names.map { makeFrame($0, closing: false) }
    static let closeFrames: [[UInt8]] = names.map { makeFrame($0, closing: true) }
}

private struct FastReaderDocumentInspection {
    let headTagEndOffset: Int
    let bodyTagStartOffset: Int
    let segmentIdentifiers: [String]
    let segmentRecords: [FastReaderSegmentRecord]
    let sentenceCount: Int
    let sentenceOwnershipValid: Bool
    let hasCompleteJapaneseCoverage: Bool
    let coverageDigest: String
    let sourceVisibleTextDigest: String
    let transportMarker: FastTransportMarkerAttributes?
    let finalizedSentenceIdentifiers: [String]?
}

/// Strict single-pass UTF-8 verifier for freshly serialized processed ebook HTML.
/// Computes the exact same `coverageDigest`, `sourceVisibleTextDigest`, Japanese
/// coverage check, `<m-s>`/`<m-m>`/`<m-c>` ownership, and segment surface texts as
/// `SwiftSoup.parse` + `inspectReaderDocument` + `canonicalReaderSegmentSurface`.
/// Returns `nil` on any ambiguous, malformed, or HTML5-tricky construct so the
/// caller falls back to `SwiftSoup.parse` as the authoritative oracle.
private func fastInspectProcessedDocumentHTML(
    _ documentHTML: Data,
    allowTransportMarker: Bool = false,
    includeSourceVisibleTextDigest: Bool = true,
    extractFinalizedSentenceIdentifiers: Bool = false
) -> FastReaderDocumentInspection? {
    let count = documentHTML.count
    guard count >= 32 else { return nil }
    return documentHTML.withUnsafeBytes { rawBuf -> FastReaderDocumentInspection? in
        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }

        // Fast-reject NUL (0x00) and CR (0x0D) via libc SIMD memchr, then validate UTF-8
        // skipping 8 ASCII bytes per word so HTML5 input matches SwiftSoup byte-for-byte.
        if memchr(base, 0x00, count) != nil || memchr(base, 0x0D, count) != nil {
            return nil
        }
        var vi = 0
        while vi < count {
            while vi + 8 <= count {
                let word = UnsafeRawPointer(base + vi).loadUnaligned(as: UInt64.self)
                if (word & 0x8080_8080_8080_8080) == 0 {
                    vi += 8
                } else {
                    break
                }
            }
            while vi < count {
                let b0 = base[vi]
                if b0 < 0x80 {
                    vi += 1
                    if vi + 8 <= count && (vi & 7) == 0 { break }
                    continue
                }
                if b0 >= 0xE0 && b0 <= 0xEF {
                    guard vi + 2 < count else { return nil }
                    let b1 = base[vi + 1], b2 = base[vi + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return nil }
                    if b0 == 0xE0 && b1 < 0xA0 { return nil }
                    if b0 == 0xED && b1 >= 0xA0 { return nil }
                    vi += 3
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard vi + 1 < count, (base[vi + 1] & 0xC0) == 0x80 else { return nil }
                    vi += 2
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard vi + 3 < count else { return nil }
                    let b1 = base[vi + 1], b2 = base[vi + 2], b3 = base[vi + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return nil }
                    if b0 == 0xF0 && b1 < 0x90 { return nil }
                    if b0 == 0xF4 && b1 >= 0x90 { return nil }
                    vi += 4
                } else {
                    return nil
                }
            }
        }

        @inline(__always)
        func lowerASCII(_ b: UInt8) -> UInt8 {
            UTF8MarkupScanner.lowerASCII(b)
        }

        @inline(__always)
        func isWS(_ b: UInt8) -> Bool {
            UTF8MarkupScanner.isHTMLWhitespace(b)
        }

        @inline(__always)
        func bytesMatchLower(_ start: Int, _ len: Int, _ expected: StaticString) -> Bool {
            UTF8MarkupScanner.bytesMatchLowercased(base, at: start, count: len, expected: expected)
        }

        @inline(__always)
        func hasUppercaseASCII(_ start: Int, _ len: Int) -> Bool {
            var i = start
            let end = start + len
            while i < end {
                let b = base[i]
                if b >= 0x41 && b <= 0x5A { return true }
                i += 1
            }
            return false
        }

        // Parse simple attribute value (no entities, no duplicate target attrs).
        // Returns `.some(value)` if found, `.some(nil)` if absent, `.none` if ambiguous.
        func parseUniqueAttribute(
            named target: StaticString,
            from start: Int,
            to end: Int,
            xmlMode: Bool
        ) -> String?? {
            if end > start,
               (memchr(base + start, 0x26, end - start) != nil || memchr(base + start, 0x3C, end - start) != nil) {
                return .none
            }
            var found: String? = nil
            var pos = start
            while pos < end {
                while pos < end && (isWS(base[pos]) || base[pos] == 0x2F) { pos += 1 }
                guard pos < end else { break }
                let aStart = pos
                while pos < end && !isWS(base[pos]) && base[pos] != 0x3D && base[pos] != 0x2F { pos += 1 }
                let aLen = pos - aStart
                guard aLen > 0 else { return .none }
                let matches = bytesMatchLower(aStart, aLen, target)
                if matches && xmlMode && hasUppercaseASCII(aStart, aLen) {
                    return .none
                }
                while pos < end && isWS(base[pos]) { pos += 1 }
                var vStart = pos
                var vEnd = pos
                if pos < end && base[pos] == 0x3D {
                    pos += 1
                    while pos < end && isWS(base[pos]) { pos += 1 }
                    if pos < end && (base[pos] == 0x22 || base[pos] == 0x27) {
                        let q = base[pos]
                        pos += 1
                        vStart = pos
                        while pos < end && base[pos] != q { pos += 1 }
                        guard pos < end else { return .none }
                        vEnd = pos
                        pos += 1
                    } else {
                        vStart = pos
                        while pos < end && !isWS(base[pos]) {
                            if base[pos] == 0x22 || base[pos] == 0x27 { return .none }
                            pos += 1
                        }
                        vEnd = pos
                    }
                }
                if matches {
                    if found != nil { return .none }
                    found = String(decoding: UnsafeBufferPointer(start: base + vStart, count: vEnd - vStart), as: UTF8.self)
                }
            }
            return .some(found)
        }

        enum RubyKind { case generated, source, ambiguous }

        func classifyRubyAttributes(from start: Int, to end: Int, xmlMode: Bool) -> RubyKind {
            if end > start,
               (memchr(base + start, 0x26, end - start) != nil || memchr(base + start, 0x3C, end - start) != nil) {
                return .ambiguous
            }
            var seenClass = false
            var seenGen = false
            var isGen = false
            var pos = start
            while pos < end {
                while pos < end && (isWS(base[pos]) || base[pos] == 0x2F) { pos += 1 }
                guard pos < end else { break }
                let aStart = pos
                while pos < end && !isWS(base[pos]) && base[pos] != 0x3D && base[pos] != 0x2F { pos += 1 }
                let aLen = pos - aStart
                guard aLen > 0 else { return .ambiguous }
                let isClass = aLen == 5 && bytesMatchLower(aStart, 5, "class")
                let isDataGen = aLen == 18 && bytesMatchLower(aStart, 18, "data-mnb-generated")
                if (isClass || isDataGen) && xmlMode && hasUppercaseASCII(aStart, aLen) {
                    return .ambiguous
                }
                while pos < end && isWS(base[pos]) { pos += 1 }
                var vStart = pos
                var vEnd = pos
                if pos < end && base[pos] == 0x3D {
                    pos += 1
                    while pos < end && isWS(base[pos]) { pos += 1 }
                    if pos < end && (base[pos] == 0x22 || base[pos] == 0x27) {
                        let q = base[pos]
                        pos += 1
                        vStart = pos
                        while pos < end && base[pos] != q { pos += 1 }
                        guard pos < end else { return .ambiguous }
                        vEnd = pos
                        pos += 1
                    } else {
                        vStart = pos
                        while pos < end && !isWS(base[pos]) {
                            if base[pos] == 0x22 || base[pos] == 0x27 { return .ambiguous }
                            pos += 1
                        }
                        vEnd = pos
                    }
                }
                if isClass {
                    if seenClass { return .ambiguous }
                    seenClass = true
                    var t = vStart
                    while t < vEnd {
                        while t < vEnd && isWS(base[t]) { t += 1 }
                        let ts = t
                        while t < vEnd && !isWS(base[t]) { t += 1 }
                        if t - ts == 7 && bytesMatchLower(ts, 7, "mnb-gen") {
                            isGen = true
                        }
                    }
                } else if isDataGen {
                    if seenGen { return .ambiguous }
                    seenGen = true
                    if vEnd - vStart == 4
                        && base[vStart] == 0x74 && base[vStart + 1] == 0x72
                        && base[vStart + 2] == 0x75 && base[vStart + 3] == 0x65 {
                        isGen = true
                    }
                }
            }
            return isGen ? .generated : .source
        }

        @inline(__always)
        func scanTagEnd(from cursor: Int) -> Int? {
            UTF8MarkupScanner.scanTagEnd(in: base, count: count, from: cursor, failOnUnquotedLessThan: true)
        }

        // Phase 1: Scan document preamble + <head> strictly up to <body>.
        var index = 0
        var headTagEndOffset = -1
        var bodyTagStartOffset = -1
        var inHead = false
        var sawHeadClose = false
        var sawHTMLOpen = false
        var sawDocType = false
        var sawXMLDeclaration = false
        var foundTransportMarker: FastTransportMarkerAttributes? = nil

        while index < count {
            while index < count && isWS(base[index]) { index += 1 }
            guard index < count, base[index] == 0x3C, index + 1 < count else { return nil }
            let next = base[index + 1]
            if next == 0x21 { // '!' -> allow leading <!DOCTYPE ...> only
                guard !sawHTMLOpen, !inHead, index + 9 < count,
                      bytesMatchLower(index + 2, 7, "doctype"),
                      let tagEnd = scanTagEnd(from: index + 9) else { return nil }
                sawDocType = true
                index = tagEnd + 1
                continue
            }
            if next == 0x3F { // '?' -> allow leading lowercase <?xml ...?> only (matches SwiftSoup.looksLikeXml)
                guard !sawDocType, !sawXMLDeclaration, !sawHTMLOpen, !inHead, index + 5 < count,
                      base[index + 2] == 0x78 && base[index + 3] == 0x6D && base[index + 4] == 0x6C,
                      (isWS(base[index + 5]) || base[index + 5] == 0x3F || base[index + 5] == 0x3E),
                      let tagEnd = scanTagEnd(from: index + 5) else { return nil }
                sawXMLDeclaration = true
                index = tagEnd + 1
                continue
            }
            let isClosing = next == 0x2F
            var cursor = isClosing ? (index + 2) : (index + 1)
            let nameStart = cursor
            while cursor < count && !isWS(base[cursor]) && base[cursor] != 0x3E && base[cursor] != 0x2F {
                cursor += 1
            }
            let nameLen = cursor - nameStart
            guard nameLen > 0, let tagEnd = scanTagEnd(from: cursor) else { return nil }
            if sawXMLDeclaration && hasUppercaseASCII(nameStart, nameLen) { return nil }
            let isSelfClosing = !isClosing && tagEnd > cursor && base[tagEnd - 1] == 0x2F

            if !isClosing && nameLen == 4 && bytesMatchLower(nameStart, 4, "html") {
                guard !sawHTMLOpen, !isSelfClosing else { return nil }
                sawHTMLOpen = true
                index = tagEnd + 1
                continue
            }
            if !isClosing && nameLen == 4 && bytesMatchLower(nameStart, 4, "head") {
                guard !inHead, !sawHeadClose, !isSelfClosing else { return nil }
                inHead = true
                headTagEndOffset = tagEnd + 1
                index = tagEnd + 1
                continue
            }
            if isClosing && nameLen == 4 && bytesMatchLower(nameStart, 4, "head") {
                guard inHead else { return nil }
                inHead = false
                sawHeadClose = true
                index = tagEnd + 1
                continue
            }
            if !isClosing && nameLen == 4 && bytesMatchLower(nameStart, 4, "body") {
                guard !inHead, headTagEndOffset >= 0, sawHeadClose, !isSelfClosing else { return nil }
                bodyTagStartOffset = index
                index = tagEnd + 1
                break
            }
            guard inHead else { return nil }
            // Only safe head elements: meta, link, base, title, style
            if !isClosing && nameLen == 4 && bytesMatchLower(nameStart, 4, "meta") {
                guard !sawXMLDeclaration || isSelfClosing else { return nil }
                guard let nameAttr = parseUniqueAttribute(named: "name", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else { return nil }
                if nameAttr == ReaderPretransformedEbookSidecarContract.transportMarkerName {
                    guard allowTransportMarker, foundTransportMarker == nil else {
                        return nil
                    }
                    guard let isPretransformed = parseUniqueAttribute(named: "data-mnb-pretransformed-ebook", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let schemaVersion = parseUniqueAttribute(named: "data-mnb-sidecar-schema-version", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let contractVersion = parseUniqueAttribute(named: "data-mnb-sidecar-contract-version", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let coverageDigest = parseUniqueAttribute(named: "data-mnb-reader-coverage-digest", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let sidecarRevision = parseUniqueAttribute(named: "data-mnb-sidecar-revision", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let segmentCount = parseUniqueAttribute(named: "data-mnb-sidecar-segment-count", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let sentenceCount = parseUniqueAttribute(named: "data-mnb-sidecar-sentence-count", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else {
                        return nil
                    }
                    foundTransportMarker = FastTransportMarkerAttributes(
                        isPretransformedEbook: isPretransformed,
                        sidecarSchemaVersion: schemaVersion,
                        sidecarContractVersion: contractVersion,
                        coverageDigest: coverageDigest,
                        sidecarRevision: sidecarRevision,
                        segmentCount: segmentCount,
                        sentenceCount: sentenceCount
                    )
                }
                index = tagEnd + 1
                continue
            }
            if !isClosing && ((nameLen == 4 && bytesMatchLower(nameStart, 4, "link"))
                || (nameLen == 4 && bytesMatchLower(nameStart, 4, "base"))) {
                guard !sawXMLDeclaration || isSelfClosing else { return nil }
                index = tagEnd + 1
                continue
            }
            if !isClosing && !isSelfClosing && ((nameLen == 5 && bytesMatchLower(nameStart, 5, "title"))
                || (nameLen == 5 && bytesMatchLower(nameStart, 5, "style"))) {
                let isStyle = lowerASCII(base[nameStart]) == 0x73
                // Scan to closing </title> or </style>; reject any forbidden head substring.
                var scan = tagEnd + 1
                var foundClose = -1
                while scan < count {
                    guard let ltPtr = memchr(base + scan, 0x3C, count - scan) else { return nil }
                    let lt = UnsafePointer(ltPtr.assumingMemoryBound(to: UInt8.self)) - base
                    guard lt + 1 < count else { return nil }
                    let c1 = base[lt + 1]
                    if c1 == 0x2F, lt + 7 < count,
                       (isStyle ? bytesMatchLower(lt + 2, 5, "style") : bytesMatchLower(lt + 2, 5, "title")),
                       (base[lt + 7] == 0x3E || isWS(base[lt + 7])) {
                        if sawXMLDeclaration && hasUppercaseASCII(lt + 2, 5) { return nil }
                        guard let closeEnd = scanTagEnd(from: lt + 7) else { return nil }
                        foundClose = closeEnd + 1
                        break
                    }
                    if sawXMLDeclaration { return nil }
                    // Bail if raw text contains anything `readerHeadSliceAllowsIsolatedMarkerVerification` forbids.
                    if c1 == 0x21 { return nil }
                    let lc1 = lowerASCII(c1)
                    if lc1 == 0x73 || lc1 == 0x6D || lc1 == 0x74 || lc1 == 0x6E || lc1 == 0x69 || lc1 == 0x78 || lc1 == 0x70 {
                        return nil
                    }
                    scan = lt + 1
                }
                guard foundClose >= 0 else { return nil }
                index = foundClose
                continue
            }
            return nil
        }

        guard headTagEndOffset >= 0, bodyTagStartOffset >= headTagEndOffset else { return nil }

        // Phase 2: Single-pass scan of <body>...</body>.
        var coverageHasher = SHA256()
        var sourceHasher = SHA256()
        var covBuf = [UInt8]()
        covBuf.reserveCapacity(8192)
        var srcBuf = [UInt8]()
        if includeSourceVisibleTextDigest {
            srcBuf.reserveCapacity(8192)
        }

        @inline(__always)
        func flushCovBuf() {
            if !covBuf.isEmpty {
                covBuf.withUnsafeBytes { coverageHasher.update(bufferPointer: $0) }
                covBuf.removeAll(keepingCapacity: true)
            }
        }

        @inline(__always)
        func flushSrcBuf() {
            if includeSourceVisibleTextDigest && !srcBuf.isEmpty {
                srcBuf.withUnsafeBytes { sourceHasher.update(bufferPointer: $0) }
                srcBuf.removeAll(keepingCapacity: true)
            }
        }

        @inline(__always)
        func appendLE64(_ value: UInt64, to buf: inout [UInt8]) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }

        @inline(__always)
        func covAppendBytes(_ bytes: [UInt8]) {
            appendLE64(UInt64(bytes.count), to: &covBuf)
            covBuf.append(contentsOf: bytes)
            if covBuf.count >= 6144 { flushCovBuf() }
        }

        @inline(__always)
        func covAppendRawSlice(start: Int, len: Int) {
            appendLE64(UInt64(len), to: &covBuf)
            covBuf.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
            if covBuf.count >= 6144 { flushCovBuf() }
        }

        @inline(__always)
        func covAppendKnownTag(_ tag: FastHTMLTag, closing: Bool) {
            let idx = Int(tag.rawValue)
            covBuf.append(contentsOf: closing ? FastHTMLTagFrames.closeFrames[idx] : FastHTMLTagFrames.openFrames[idx])
            if covBuf.count >= 6144 { flushCovBuf() }
        }

        @inline(__always)
        func covAppendTag(_ tagName: String, closing: Bool) {
            let extra = closing ? 3 : 2
            appendLE64(UInt64(tagName.utf8.count + extra), to: &covBuf)
            covBuf.append(0x3C)
            if closing { covBuf.append(0x2F) }
            covBuf.append(contentsOf: tagName.utf8)
            covBuf.append(0x3E)
            if covBuf.count >= 6144 { flushCovBuf() }
        }

        @inline(__always)
        func srcAppendRaw(_ bytes: [UInt8]) {
            guard includeSourceVisibleTextDigest else { return }
            srcBuf.append(contentsOf: bytes)
            if srcBuf.count >= 6144 { flushSrcBuf() }
        }

        @inline(__always)
        func srcAppendRawSlice(start: Int, len: Int) {
            guard includeSourceVisibleTextDigest else { return }
            srcBuf.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
            if srcBuf.count >= 6144 { flushSrcBuf() }
        }

        @inline(__always)
        func srcAppendField(_ bytes: [UInt8]) {
            guard includeSourceVisibleTextDigest else { return }
            appendLE64(UInt64(bytes.count), to: &srcBuf)
            srcBuf.append(contentsOf: bytes)
            if srcBuf.count >= 6144 { flushSrcBuf() }
        }

        covAppendKnownTag(.body, closing: false)

        var tagStack = [FastHTMLTag]()
        tagStack.reserveCapacity(16)
        tagStack.append(.body)
        var otherTagStack = [String]()
        var pDepth = 0
        var aDepth = 0

        let estimatedSegments = max(64, count / 100)
        var segmentIdentifiers = [String]()
        segmentIdentifiers.reserveCapacity(estimatedSegments)
        var segmentRecords = [FastReaderSegmentRecord]()
        segmentRecords.reserveCapacity(estimatedSegments)
        var sentenceIdentifiers = Set<String>()
        var sentenceCount = 0
        var sentenceOwnershipValid = true
        var hasCompleteJapaneseCoverage = true
        var finalizedSentenceIDs = [String]()
        var finalizedSentenceIDsValid = extractFinalizedSentenceIdentifiers

        var activeSentenceID: String? = nil
        let dashBytes: [UInt8] = [0x2D]
        var activeSentenceIDBytes: [UInt8] = dashBytes
        var activeSentenceOwned = false
        var activeOwnedCoverageSentenceID: String? = nil
        var paragraphStack = [String?]()

        var inSegment = false
        var currentSegmentID = ""
        var currentSegmentSentenceID: String? = nil
        var currentSegmentSentenceOwned = false
        var currentSegmentParagraphID: String? = nil
        var currentSegmentSurfaceBytes = [UInt8]()

        var inRuby = false
        var inSourceRuby = false
        var rubyAnnotationDepth = 0
        var sourceRubyAnnotationTag: UInt8 = 0 // 0=none, 1=rt, 2=rp
        var sourceRubyBaseBytes = [UInt8]()
        var sourceRubyCurrentAnnotationBytes = [UInt8]()
        var sourceRubyAnnotations = [(isRT: Bool, bytes: [UInt8])]()

        var textRunBytes = [UInt8]()
        textRunBytes.reserveCapacity(256)

        @inline(__always)
        func bytesContainJapaneseScalar(_ bytes: [UInt8]) -> Bool {
            var i = 0
            let n = bytes.count
            while i < n {
                let b0 = bytes[i]
                if b0 < 0x80 {
                    i += 1
                    continue
                }
                let scalar: UInt32
                if b0 < 0xE0 {
                    scalar = (UInt32(b0 & 0x1F) << 6) | UInt32(bytes[i + 1] & 0x3F)
                    i += 2
                } else if b0 < 0xF0 {
                    scalar = (UInt32(b0 & 0x0F) << 12)
                        | (UInt32(bytes[i + 1] & 0x3F) << 6)
                        | UInt32(bytes[i + 2] & 0x3F)
                    i += 3
                } else {
                    scalar = (UInt32(b0 & 0x07) << 18)
                        | (UInt32(bytes[i + 1] & 0x3F) << 12)
                        | (UInt32(bytes[i + 2] & 0x3F) << 6)
                        | UInt32(bytes[i + 3] & 0x3F)
                    i += 4
                }
                switch scalar {
                case 0x3005...0x3007, 0x3031...0x3035, 0x303B,
                     0x3040...0x30FF, 0x31F0...0x31FF,
                     0x3400...0x4DBF, 0x4E00...0x9FFF,
                     0xF900...0xFAFF, 0xFF66...0xFF9F,
                     0x1AFF0...0x1AFFF, 0x1B000...0x1B12F,
                     0x20000...0x3134F:
                    return true
                default:
                    continue
                }
            }
            return false
        }

        @inline(__always)
        func sliceContainsJapaneseScalar(start: Int, len: Int) -> Bool {
            var i = start
            let end = start + len
            while i < end {
                let b0 = base[i]
                if b0 < 0x80 {
                    i += 1
                    continue
                }
                let scalar: UInt32
                if b0 < 0xE0 {
                    scalar = (UInt32(b0 & 0x1F) << 6) | UInt32(base[i + 1] & 0x3F)
                    i += 2
                } else if b0 < 0xF0 {
                    scalar = (UInt32(b0 & 0x0F) << 12)
                        | (UInt32(base[i + 1] & 0x3F) << 6)
                        | UInt32(base[i + 2] & 0x3F)
                    i += 3
                } else {
                    scalar = (UInt32(b0 & 0x07) << 18)
                        | (UInt32(base[i + 1] & 0x3F) << 12)
                        | (UInt32(base[i + 2] & 0x3F) << 6)
                        | UInt32(base[i + 3] & 0x3F)
                    i += 4
                }
                switch scalar {
                case 0x3005...0x3007, 0x3031...0x3035, 0x303B,
                     0x3040...0x30FF, 0x31F0...0x31FF,
                     0x3400...0x4DBF, 0x4E00...0x9FFF,
                     0xF900...0xFAFF, 0xFF66...0xFF9F,
                     0x1AFF0...0x1AFFF, 0x1B000...0x1B12F,
                     0x20000...0x3134F:
                    return true
                default:
                    continue
                }
            }
            return false
        }

        @inline(__always)
        func flushPlainTextSlice(start: Int, len: Int) {
            guard len > 0 else { return }
            covAppendBytes(activeSentenceIDBytes)
            covAppendRawSlice(start: start, len: len)
            if rubyAnnotationDepth == 0 {
                if hasCompleteJapaneseCoverage,
                   activeOwnedCoverageSentenceID == nil,
                   sliceContainsJapaneseScalar(start: start, len: len) {
                    hasCompleteJapaneseCoverage = false
                }
                if inSourceRuby {
                    sourceRubyBaseBytes.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
                } else {
                    srcAppendRawSlice(start: start, len: len)
                }
                if inSegment {
                    currentSegmentSurfaceBytes.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
                }
            } else if inSourceRuby {
                sourceRubyCurrentAnnotationBytes.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
            }
        }

        @inline(__always)
        func flushTextRun() {
            guard !textRunBytes.isEmpty else { return }
            covAppendBytes(activeSentenceIDBytes)
            covAppendBytes(textRunBytes)
            if rubyAnnotationDepth == 0 {
                if hasCompleteJapaneseCoverage,
                   activeOwnedCoverageSentenceID == nil,
                   bytesContainJapaneseScalar(textRunBytes) {
                    hasCompleteJapaneseCoverage = false
                }
                if inSourceRuby {
                    sourceRubyBaseBytes.append(contentsOf: textRunBytes)
                } else {
                    srcAppendRaw(textRunBytes)
                }
                if inSegment {
                    currentSegmentSurfaceBytes.append(contentsOf: textRunBytes)
                }
            } else if inSourceRuby {
                sourceRubyCurrentAnnotationBytes.append(contentsOf: textRunBytes)
            }
            textRunBytes.removeAll(keepingCapacity: true)
        }

        @inline(__always)
        func isVoidBodyTag(_ start: Int, _ len: Int) -> Bool {
            switch len {
            case 2: return bytesMatchLower(start, 2, "br") || bytesMatchLower(start, 2, "hr")
            case 3: return bytesMatchLower(start, 3, "img") || bytesMatchLower(start, 3, "wbr") || bytesMatchLower(start, 3, "col")
            case 4: return bytesMatchLower(start, 4, "area") || bytesMatchLower(start, 4, "base") || bytesMatchLower(start, 4, "link") || bytesMatchLower(start, 4, "meta")
            case 5: return bytesMatchLower(start, 5, "embed") || bytesMatchLower(start, 5, "input") || bytesMatchLower(start, 5, "param") || bytesMatchLower(start, 5, "track")
            case 6: return bytesMatchLower(start, 6, "source")
            default: return false
            }
        }

        @inline(__always)
        func isBlockClosingP(_ tag: String) -> Bool {
            switch tag {
            case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                 "ul", "ol", "li", "blockquote", "section", "article",
                 "aside", "header", "footer", "nav", "main", "pre",
                 "hr", "dl", "dt", "dd", "figure", "figcaption",
                 "form", "fieldset", "address", "table",
                 "details", "summary", "menu", "hgroup", "dialog",
                 "center", "dir", "listing", "search":
                return true
            default:
                return false
            }
        }

        var bodyClosed = false
        while index < count {
            let b = base[index]
            if b == 0x3C { // '<'
                guard index + 1 < count else { return nil }
                let next = base[index + 1]
                if next == 0x21 || next == 0x3F { return nil }
                let isClosing = next == 0x2F
                var cursor = isClosing ? (index + 2) : (index + 1)
                let nameStart = cursor
                while cursor < count && !isWS(base[cursor]) && base[cursor] != 0x3E && base[cursor] != 0x2F {
                    cursor += 1
                }
                let nameLen = cursor - nameStart
                guard nameLen > 0, let tagEnd = scanTagEnd(from: cursor) else { return nil }
                if sawXMLDeclaration && hasUppercaseASCII(nameStart, nameLen) { return nil }
                let isSelfClosing = !isClosing && tagEnd > cursor && base[tagEnd - 1] == 0x2F

                // Classify tag directly into FastHTMLTag enum to avoid String allocation
                // and Unicode String equality comparisons across thousands of tags.
                let tag: FastHTMLTag
                var otherTagName = ""
                if nameLen == 3 && lowerASCII(base[nameStart]) == 0x6D && base[nameStart + 1] == 0x2D {
                    let c2 = lowerASCII(base[nameStart + 2])
                    if c2 == 0x6D { tag = .mM }
                    else if c2 == 0x73 { tag = .mS }
                    else if c2 == 0x63 { tag = .mC }
                    else if c2 == 0x74 { tag = .mT }
                    else {
                        tag = .other
                        otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                    }
                } else if nameLen == 1 {
                    let c0 = lowerASCII(base[nameStart])
                    if c0 == 0x70 { tag = .p }
                    else if c0 == 0x61 { tag = .a }
                    else {
                        tag = .other
                        otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                    }
                } else if nameLen == 2 {
                    let c0 = lowerASCII(base[nameStart])
                    let c1 = lowerASCII(base[nameStart + 1])
                    if c0 == 0x72 && c1 == 0x74 { tag = .rt }
                    else if c0 == 0x72 && c1 == 0x70 { tag = .rp }
                    else if c0 == 0x72 && c1 == 0x62 { tag = .rb }
                    else if c0 == 0x62 && c1 == 0x72 { tag = .br }
                    else if c0 == 0x6C && c1 == 0x69 { tag = .li }
                    else if c0 == 0x75 && c1 == 0x6C { tag = .ul }
                    else if c0 == 0x6F && c1 == 0x6C { tag = .ol }
                    else if c0 == 0x64 && c1 == 0x74 { tag = .dt }
                    else if c0 == 0x64 && c1 == 0x64 { tag = .dd }
                    else {
                        tag = .other
                        otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                    }
                } else if nameLen == 4 {
                    if bytesMatchLower(nameStart, 4, "ruby") { tag = .ruby }
                    else if bytesMatchLower(nameStart, 4, "span") { tag = .span }
                    else if bytesMatchLower(nameStart, 4, "body") { tag = .body }
                    else if bytesMatchLower(nameStart, 4, "menu") { tag = .menu }
                    else {
                        tag = .other
                        otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                    }
                } else if nameLen == 3 {
                    if bytesMatchLower(nameStart, 3, "div") { tag = .div }
                    else if bytesMatchLower(nameStart, 3, "rtc") { tag = .rtc }
                    else {
                        tag = .other
                        otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                    }
                } else if nameLen == 6 && bytesMatchLower(nameStart, 6, "script") {
                    tag = .script
                } else {
                    tag = .other
                    otherTagName = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameLen), as: UTF8.self).lowercased()
                }

                if !textRunBytes.isEmpty {
                    flushTextRun()
                }

                if tag == .body {
                    guard isClosing, tagStack.count == 1, tagStack[0] == .body,
                          !inSegment, !inRuby, activeSentenceID == nil, paragraphStack.isEmpty else {
                        return nil
                    }
                    tagStack.removeLast()
                    index = tagEnd + 1
                    bodyClosed = true
                    break
                }

                // Handle generated <script id="mnb-segment-metadata-aggregate">...</script> directly
                // (its raw JSON payload is a single DataNode hashed as "#data" + bytes in coverageHasher).
                if tag == .script {
                    guard !isClosing, !isSelfClosing, !inSegment, !inRuby, activeSentenceID == nil,
                          let scriptID = parseUniqueAttribute(named: "id", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          scriptID == "mnb-segment-metadata-aggregate" else {
                        return nil
                    }
                    let dataStart = tagEnd + 1
                    guard let ltPtr = memchr(base + dataStart, 0x3C, count - dataStart) else { return nil }
                    let ltPos = UnsafePointer(ltPtr.assumingMemoryBound(to: UInt8.self)) - base
                    guard ltPos + 8 < count,
                          base[ltPos + 1] == 0x2F,
                          bytesMatchLower(ltPos + 2, 6, "script"),
                          (!sawXMLDeclaration || !hasUppercaseASCII(ltPos + 2, 6)),
                          (base[ltPos + 8] == 0x3E || isWS(base[ltPos + 8])),
                          let closeEnd = scanTagEnd(from: ltPos + 8) else {
                        return nil
                    }
                    covAppendKnownTag(.script, closing: false)
                    let dataLen = ltPos - dataStart
                    if dataLen > 0 {
                        if sawXMLDeclaration && memchr(base + dataStart, 0x26, dataLen) != nil {
                            return nil
                        }
                        // SwiftSoup.parse auto-selects XmlTreeBuilder when input starts with `<?xml`,
                        // parsing <script> text as a TextNode ("-"), whereas HtmlTreeBuilder parses
                        // <script> content as a DataNode ("#data").
                        covAppendBytes(sawXMLDeclaration ? dashBytes : [0x23, 0x64, 0x61, 0x74, 0x61])
                        appendLE64(UInt64(dataLen), to: &covBuf)
                        flushCovBuf()
                        coverageHasher.update(bufferPointer: UnsafeRawBufferPointer(start: base + dataStart, count: dataLen))
                    }
                    covAppendKnownTag(.script, closing: true)
                    index = closeEnd + 1
                    continue
                }

                // Bail on excluded/raw-text/foreign/table/complex HTML5 tags inside <body>.
                if tag == .other {
                    switch otherTagName {
                    case "style", "template", "noscript", "iframe", "textarea",
                         "xmp", "plaintext", "title", "svg", "math", "noembed", "noframes",
                         "meta", "table", "tbody", "thead", "tfoot", "tr", "td", "th", "colgroup",
                         "select", "option", "optgroup", "head", "html":
                        return nil
                    default:
                        break
                    }
                }

                if isClosing {
                    guard !tagStack.isEmpty, tagStack.last == tag else { return nil }
                    tagStack.removeLast()
                    if tag == .other {
                        guard !otherTagStack.isEmpty, otherTagStack.last == otherTagName else { return nil }
                        otherTagStack.removeLast()
                    }
                    switch tag {
                    case .mM:
                        guard inSegment else { return nil }
                        let surface = String(decoding: currentSegmentSurfaceBytes, as: UTF8.self)
                        segmentRecords.append(FastReaderSegmentRecord(
                            runtimeIdentifier: currentSegmentID,
                            sentenceIdentifier: currentSegmentSentenceID,
                            sentenceOwned: currentSegmentSentenceOwned,
                            paragraphIdentifier: currentSegmentParagraphID,
                            surfaceText: surface
                        ))
                        currentSegmentSurfaceBytes.removeAll(keepingCapacity: true)
                        inSegment = false
                    case .mS:
                        activeSentenceID = nil
                        activeSentenceIDBytes = dashBytes
                        activeSentenceOwned = false
                        activeOwnedCoverageSentenceID = nil
                    case .mC:
                        guard !paragraphStack.isEmpty else { return nil }
                        paragraphStack.removeLast()
                    case .rt, .rp:
                        guard rubyAnnotationDepth > 0 else { return nil }
                        rubyAnnotationDepth -= 1
                        if inSourceRuby {
                            let isRT = tag == .rt
                            let expectedCode: UInt8 = isRT ? 1 : 2
                            guard sourceRubyAnnotationTag == expectedCode else { return nil }
                            sourceRubyAnnotations.append((isRT: isRT, bytes: sourceRubyCurrentAnnotationBytes))
                            sourceRubyCurrentAnnotationBytes.removeAll(keepingCapacity: true)
                            sourceRubyAnnotationTag = 0
                        }
                    case .ruby:
                        guard inRuby, rubyAnnotationDepth == 0 else { return nil }
                        if inSourceRuby {
                            guard sourceRubyAnnotationTag == 0 else { return nil }
                            srcAppendField([0x23, 0x73, 0x6F, 0x75, 0x72, 0x63, 0x65, 0x2D, 0x72, 0x75, 0x62, 0x79]) // "#source-ruby"
                            srcAppendField(sourceRubyBaseBytes)
                            for ann in sourceRubyAnnotations {
                                srcAppendField(ann.isRT ? [0x72, 0x74] : [0x72, 0x70])
                                srcAppendField(ann.bytes)
                            }
                            if !sourceRubyBaseBytes.isEmpty {
                                srcAppendRaw(sourceRubyBaseBytes)
                            }
                            sourceRubyBaseBytes.removeAll(keepingCapacity: true)
                            sourceRubyAnnotations.removeAll(keepingCapacity: true)
                            inSourceRuby = false
                        }
                        inRuby = false
                    case .p:
                        pDepth -= 1
                    case .a:
                        aDepth -= 1
                    default:
                        break
                    }
                    if tag != .other {
                        covAppendKnownTag(tag, closing: true)
                    } else {
                        covAppendTag(otherTagName, closing: true)
                    }
                    index = tagEnd + 1
                    continue
                }

                // Opening tag inside <body>
                if pDepth > 0 && (tag.isBlockClosingP || (tag == .other && isBlockClosingP(otherTagName))) {
                    return nil
                }
                if aDepth > 0 && tag == .a {
                    return nil
                }
                if tag == .li {
                    for ancestor in tagStack.reversed() {
                        if ancestor == .li { return nil }
                        if ancestor == .ul || ancestor == .ol || ancestor == .menu { break }
                    }
                }
                if (tag == .dt || tag == .dd)
                    && (tagStack.last == .dt || tagStack.last == .dd) {
                    return nil
                }
                if (tag == .rt || tag == .rp || tag == .rb || tag == .rtc)
                    && (tagStack.last == .rt || tagStack.last == .rp || tagStack.last == .rb || tagStack.last == .rtc) {
                    return nil
                }

                if tag == .br || (tag == .other && isVoidBodyTag(nameStart, nameLen)) {
                    guard !sawXMLDeclaration || isSelfClosing else { return nil }
                    if tag != .other {
                        covAppendKnownTag(tag, closing: false)
                        covAppendKnownTag(tag, closing: true)
                    } else {
                        covAppendTag(otherTagName, closing: false)
                        covAppendTag(otherTagName, closing: true)
                    }
                    index = tagEnd + 1
                    continue
                }

                guard !isSelfClosing else { return nil }

                switch tag {
                case .mM:
                    guard !inSegment else { return nil }
                    // Tight fast path for the 99.9% `<m-m id="VALUE">` shape.
                    let id: String
                    if cursor + 6 <= tagEnd
                        && base[cursor] == 0x20
                        && base[cursor + 1] == 0x69 // i
                        && base[cursor + 2] == 0x64 // d
                        && base[cursor + 3] == 0x3D // =
                        && base[cursor + 4] == 0x22 { // "
                        var p = cursor + 5
                        var clean = true
                        while p < tagEnd {
                            let c = base[p]
                            if c == 0x22 { break }
                            if c == 0x26 || c == 0x3C { clean = false; break }
                            p += 1
                        }
                        if clean && p < tagEnd && p + 1 == tagEnd && p > cursor + 5 {
                            id = String(decoding: UnsafeBufferPointer(start: base + cursor + 5, count: p - (cursor + 5)), as: UTF8.self)
                        } else {
                            guard let parsedID = parseUniqueAttribute(named: "id", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else {
                                return nil
                            }
                            let resolved = parsedID ?? ""
                            guard !resolved.isEmpty else { return nil }
                            id = resolved
                        }
                    } else {
                        guard let parsedID = parseUniqueAttribute(named: "id", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else {
                            return nil
                        }
                        let resolved = parsedID ?? ""
                        guard !resolved.isEmpty else { return nil }
                        id = resolved
                    }
                    segmentIdentifiers.append(id)
                    inSegment = true
                    currentSegmentID = id
                    currentSegmentSentenceID = activeSentenceID
                    currentSegmentSentenceOwned = activeSentenceOwned
                    currentSegmentParagraphID = paragraphStack.last ?? nil
                    currentSegmentSurfaceBytes.removeAll(keepingCapacity: true)
                case .mS:
                    guard activeSentenceID == nil else { return nil }
                    guard let parsedSID = parseUniqueAttribute(named: "sid", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration),
                          let parsedOwned = parseUniqueAttribute(named: "o", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else {
                        return nil
                    }
                    let sid = parsedSID ?? ""
                    let owned = parsedOwned == "true"
                    sentenceCount += 1
                    if sid.isEmpty || !owned || !sentenceIdentifiers.insert(sid).inserted {
                        sentenceOwnershipValid = false
                        finalizedSentenceIDsValid = false
                    } else if finalizedSentenceIDsValid {
                        if let parsedH = parseUniqueAttribute(named: "h", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) {
                            if let nativeHash = parsedH, !nativeHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                finalizedSentenceIDs.append(sid)
                            }
                        } else {
                            finalizedSentenceIDsValid = false
                        }
                    }
                    activeSentenceID = sid
                    activeSentenceIDBytes = Array(sid.utf8)
                    activeSentenceOwned = owned
                    if rubyAnnotationDepth == 0 {
                        if owned && !sid.isEmpty {
                            activeOwnedCoverageSentenceID = sid
                        } else {
                            hasCompleteJapaneseCoverage = false
                        }
                    }
                case .mC:
                    guard let parsedPID = parseUniqueAttribute(named: "pid", from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) else {
                        return nil
                    }
                    paragraphStack.append(parsedPID ?? "")
                case .ruby:
                    guard !inRuby, rubyAnnotationDepth == 0 else { return nil }
                    switch classifyRubyAttributes(from: cursor, to: tagEnd, xmlMode: sawXMLDeclaration) {
                    case .ambiguous:
                        return nil
                    case .generated:
                        inRuby = true
                        inSourceRuby = false
                    case .source:
                        inRuby = true
                        inSourceRuby = true
                        sourceRubyAnnotationTag = 0
                        sourceRubyBaseBytes.removeAll(keepingCapacity: true)
                        sourceRubyCurrentAnnotationBytes.removeAll(keepingCapacity: true)
                        sourceRubyAnnotations.removeAll(keepingCapacity: true)
                    }
                case .rt, .rp:
                    guard inRuby else { return nil }
                    if inSourceRuby {
                        guard sourceRubyAnnotationTag == 0 else { return nil }
                        sourceRubyAnnotationTag = tag == .rt ? 1 : 2
                    }
                    rubyAnnotationDepth += 1
                case .p:
                    pDepth += 1
                case .a:
                    aDepth += 1
                default:
                    break
                }

                if tag != .other {
                    covAppendKnownTag(tag, closing: false)
                } else {
                    covAppendTag(otherTagName, closing: false)
                    otherTagStack.append(otherTagName)
                }
                tagStack.append(tag)
                index = tagEnd + 1
                continue
            }
            if b == 0x26 { // '&'
                guard let nextIndex = UTF8MarkupScanner.decodeEntityUTF8(
                    in: base,
                    count: count,
                    from: index,
                    includeNBSP: true,
                    rejectC1Controls: true,
                    stopOnLessThan: true,
                    appendByte: { textRunBytes.append($0) }
                ) else { return nil }
                index = nextIndex
                continue
            }
            // Fast scan plain text up to next '<' or '&'.
            let runStart = index
            index += 1
            while index < count && base[index] != 0x3C && base[index] != 0x26 {
                index += 1
            }
            if textRunBytes.isEmpty && (index == count || base[index] == 0x3C) {
                flushPlainTextSlice(start: runStart, len: index - runStart)
            } else {
                textRunBytes.append(contentsOf: UnsafeBufferPointer(start: base + runStart, count: index - runStart))
            }
        }

        guard bodyClosed else { return nil }

        // Phase 3: Scan trailing whitespace + </html> + trailing whitespace.
        // SwiftSoup's HTML parser does not append trailing whitespace after </body>
        // into document.body(); validate that only whitespace + </html> follow.
        var sawHTMLClose = false
        while index < count {
            let b = base[index]
            if isWS(b) {
                index += 1
                continue
            }
            if !sawHTMLClose && b == 0x3C && index + 6 < count && base[index + 1] == 0x2F
                && bytesMatchLower(index + 2, 4, "html")
                && (!sawXMLDeclaration || !hasUppercaseASCII(index + 2, 4))
                && (base[index + 6] == 0x3E || isWS(base[index + 6])) {
                guard let closeEnd = scanTagEnd(from: index + 6) else { return nil }
                sawHTMLClose = true
                index = closeEnd + 1
                continue
            }
            return nil
        }
        guard sawHTMLClose else { return nil }
        covAppendKnownTag(.body, closing: true)
        flushCovBuf()
        flushSrcBuf()

        return FastReaderDocumentInspection(
            headTagEndOffset: headTagEndOffset,
            bodyTagStartOffset: bodyTagStartOffset,
            segmentIdentifiers: segmentIdentifiers,
            segmentRecords: segmentRecords,
            sentenceCount: sentenceCount,
            sentenceOwnershipValid: sentenceOwnershipValid,
            hasCompleteJapaneseCoverage: hasCompleteJapaneseCoverage,
            coverageDigest: readerSHA256Hex(coverageHasher.finalize()),
            sourceVisibleTextDigest: includeSourceVisibleTextDigest ? readerSHA256Hex(sourceHasher.finalize()) : "",
            transportMarker: foundTransportMarker,
            finalizedSentenceIdentifiers: finalizedSentenceIDsValid ? finalizedSentenceIDs : nil
        )
    }
}

internal func fastInspectProcessedDocumentHTMLDidMatchForTesting(
    _ documentHTML: Data,
    allowTransportMarker: Bool = false
) -> Bool {
    fastInspectProcessedDocumentHTML(
        documentHTML,
        allowTransportMarker: allowTransportMarker
    ) != nil
}

private func readerDocumentHTMLByInstallingOwnershipMarker(
    fast: FastReaderDocumentInspection,
    documentHTML: Data,
    segmentSidecar: Data,
    expectedSourceVisibleTextDigest: String?,
    sidecarGroup: DispatchGroup? = nil,
    sidecarBox: PrevalidatedSidecarBox? = nil,
    coldTrace: Bool = false,
    t0: CFAbsoluteTime = 0,
    tInspect: CFAbsoluteTime = 0
) -> Data? {
    guard fast.hasCompleteJapaneseCoverage else {
#if DEBUG
        if coldTrace { print("[COLD-PERF] proofFast.fallback reason=japaneseCoverage") }
#endif
        return nil
    }
    if let expectedSourceVisibleTextDigest,
       fast.sourceVisibleTextDigest != expectedSourceVisibleTextDigest {
#if DEBUG
        if coldTrace { print("[COLD-PERF] proofFast.fallback reason=sourceVisibleTextDigest") }
#endif
        return nil
    }
    guard fast.sentenceOwnershipValid else {
#if DEBUG
        if coldTrace { print("[COLD-PERF] proofFast.fallback reason=sentenceOwnership") }
#endif
        return nil
    }
    if segmentSidecar.isEmpty {
        guard fast.segmentIdentifiers.isEmpty else { return nil }
        let marker = readerPretransformedEbookOwnershipMarker(
            segmentSidecar: segmentSidecar,
            segmentCount: 0,
            sentenceCount: fast.sentenceCount,
            coverageDigest: fast.coverageDigest
        )
        let insertionIndex = documentHTML.index(documentHTML.startIndex, offsetBy: fast.headTagEndOffset)
        var markedDocumentHTML = Data()
        markedDocumentHTML.reserveCapacity(documentHTML.count + marker.count)
        markedDocumentHTML.append(documentHTML[..<insertionIndex])
        markedDocumentHTML.append(marker)
        markedDocumentHTML.append(documentHTML[insertionIndex...])
        let markedBodyStart = markedDocumentHTML.index(
            markedDocumentHTML.startIndex,
            offsetBy: fast.bodyTagStartOffset + marker.count
        )
        if let markedHeadHTML = String(data: markedDocumentHTML[..<markedBodyStart], encoding: .utf8),
           let markedHeadDoc = try? SwiftSoup.parse(markedHeadHTML + "<body></body></html>"),
           markedHeadDoc.body()?.childNodeSize() == 0,
           (try? markedHeadDoc.select("m-m, m-s, script#mnb-segment-metadata").isEmpty()) == true {
            let headMarkers = readerPretransformedEbookTransportMarkers(in: markedHeadDoc)
            if headMarkers.count == 1,
               let installedMarker = headMarkers.first,
               (try? installedMarker.attr("data-mnb-pretransformed-ebook")) == "true",
               (try? installedMarker.attr("data-mnb-sidecar-schema-version")) == String(ReaderCompactSegmentSidecarSchema.currentVersion),
               (try? installedMarker.attr("data-mnb-sidecar-contract-version")) == String(ReaderPretransformedEbookSidecarContract.contractVersion),
               (try? installedMarker.attr(ReaderPretransformedEbookSidecarContract.coverageDigestAttribute)) == fast.coverageDigest,
               (try? installedMarker.attr("data-mnb-sidecar-revision")) == String(stableHash(data: Data()), radix: 16, uppercase: true),
               (try? installedMarker.attr("data-mnb-sidecar-segment-count")) == "0",
               (try? installedMarker.attr("data-mnb-sidecar-sentence-count")) == String(fast.sentenceCount) {
                return markedDocumentHTML
            }
        }
        return nil
    }
    let resolvedProjections: [ReaderSegmentSidecarIdentityProjection]?
    if let sidecarGroup, let sidecarBox {
        sidecarGroup.wait()
        if let prevalidated = sidecarBox.result,
           prevalidated.projections.count == fast.segmentIdentifiers.count,
           prevalidated.projections.elementsEqual(fast.segmentIdentifiers, by: { $0.runtimeIdentifier == $1 }) {
            resolvedProjections = prevalidated.projections
        } else {
            resolvedProjections = nil
        }
    } else {
        resolvedProjections = validatedReaderSegmentSidecarIdentityProjections(
            segmentSidecar,
            generatedSegmentIdentifiers: fast.segmentIdentifiers
        )
    }
    guard !fast.segmentIdentifiers.isEmpty,
          fast.sentenceCount > 0,
          let projections = resolvedProjections,
          fast.segmentRecords.count == projections.count else {
#if DEBUG
        if coldTrace { print("[COLD-PERF] proofFast.fallback reason=projectionsCount") }
#endif
        return nil
    }
    for i in 0..<projections.count {
        let record = fast.segmentRecords[i]
        let projection = projections[i]
        if record.runtimeIdentifier != projection.runtimeIdentifier
            || record.sentenceIdentifier != projection.sentenceIdentifier
            || !record.sentenceOwned
            || record.paragraphIdentifier != projection.paragraphIdentifier
            || record.surfaceText != projection.surfaceText {
#if DEBUG
            if coldTrace {
                print("[COLD-PERF] proofFast.fallback reason=projectionMismatch idx=\(i) id=\(record.runtimeIdentifier) fastSurf=\(record.surfaceText.prefix(20)) sidecarSurf=\(projection.surfaceText.prefix(20)) fastPID=\(record.paragraphIdentifier ?? "nil") sidecarPID=\(projection.paragraphIdentifier)")
            }
#endif
            return nil
        }
    }
    let sidecarRevisionHex = sidecarBox?.revisionHex.isEmpty == false
        ? sidecarBox!.revisionHex
        : String(fastStableHash(data: segmentSidecar), radix: 16, uppercase: true)
    let marker = readerPretransformedEbookOwnershipMarker(
        segmentSidecar: segmentSidecar,
        segmentCount: projections.count,
        sentenceCount: fast.sentenceCount,
        coverageDigest: fast.coverageDigest,
        precomputedRevisionHex: sidecarRevisionHex
    )
#if DEBUG
    let tBeforeInsert = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
    let insertionIndex = documentHTML.index(documentHTML.startIndex, offsetBy: fast.headTagEndOffset)
    var markedDocumentHTML = Data()
    markedDocumentHTML.reserveCapacity(documentHTML.count + marker.count)
    markedDocumentHTML.append(documentHTML[..<insertionIndex])
    markedDocumentHTML.append(marker)
    markedDocumentHTML.append(documentHTML[insertionIndex...])
    let markedBodyStart = markedDocumentHTML.index(
        markedDocumentHTML.startIndex,
        offsetBy: fast.bodyTagStartOffset + marker.count
    )
    if let markedHeadHTML = String(data: markedDocumentHTML[..<markedBodyStart], encoding: .utf8),
       let markedHeadDoc = try? SwiftSoup.parse(markedHeadHTML + "<body></body></html>"),
       markedHeadDoc.body()?.childNodeSize() == 0,
       !readerDocumentContainsForbiddenHeadElements(markedHeadDoc) {
        let headMarkers = readerPretransformedEbookTransportMarkers(in: markedHeadDoc)
        if headMarkers.count == 1,
           let installedMarker = headMarkers.first,
           (try? installedMarker.attr("data-mnb-pretransformed-ebook")) == "true",
           (try? installedMarker.attr("data-mnb-sidecar-schema-version")) == String(ReaderCompactSegmentSidecarSchema.currentVersion),
           (try? installedMarker.attr("data-mnb-sidecar-contract-version")) == String(ReaderPretransformedEbookSidecarContract.contractVersion),
           (try? installedMarker.attr(ReaderPretransformedEbookSidecarContract.coverageDigestAttribute)) == fast.coverageDigest,
           (try? installedMarker.attr("data-mnb-sidecar-revision")) == sidecarRevisionHex,
           (try? installedMarker.attr("data-mnb-sidecar-segment-count")) == String(projections.count),
           (try? installedMarker.attr("data-mnb-sidecar-sentence-count")) == String(fast.sentenceCount) {
#if DEBUG
            if coldTrace {
                let tEnd = CFAbsoluteTimeGetCurrent()
                let ms = { (d: Double) in Int((d * 1000).rounded()) }
                print("[COLD-PERF] proofComplete fast=true parse=0ms inspect=\(ms(tInspect - t0))ms sidecar=\(ms(tBeforeInsert - tInspect))ms insert=\(ms(tEnd - tBeforeInsert))ms total=\(ms(tEnd - t0))ms")
            }
#endif
            return markedDocumentHTML
        }
    }
#if DEBUG
    if coldTrace { print("[COLD-PERF] proofFast.fallback reason=headVerify") }
#endif
    return nil
}

private final class PrevalidatedSidecarBox: @unchecked Sendable {
    var result: (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)?
    var revisionHex: String = ""
}

private func readerDocumentHTMLByInstallingOwnershipMarker(
    _ documentHTML: Data,
    segmentSidecar: Data,
    expectedSourceVisibleTextDigest: String
) -> Data? {
#if DEBUG
    let coldTrace = ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
    let t0 = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#else
    let coldTrace = false
    let t0: CFAbsoluteTime = 0
#endif
    // Overlap JSON sidecar decoding + structural validation + sidecar revision hash
    // with HTML inspection.
    let sidecarGroup: DispatchGroup?
    let sidecarBox: PrevalidatedSidecarBox?
    if !segmentSidecar.isEmpty && documentHTML.count >= 4096 {
        let group = DispatchGroup()
        let box = PrevalidatedSidecarBox()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.revisionHex = String(fastStableHash(data: segmentSidecar), radix: 16, uppercase: true)
            box.result = prevalidatedReaderSegmentSidecarIdentityProjections(segmentSidecar)
            group.leave()
        }
        sidecarGroup = group
        sidecarBox = box
    } else {
        sidecarGroup = nil
        sidecarBox = nil
    }
    defer { sidecarGroup?.wait() }

    // Fast single-pass UTF-8 verification avoiding full SwiftSoup parse (~190ms)
    // and DOM walk (~40ms) on clean freshly serialized chapters.
    // On ANY mismatch or ambiguity, fall through to SwiftSoup as the authoritative oracle.
    if let fast = fastInspectProcessedDocumentHTML(documentHTML) {
#if DEBUG
        let tInspect = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#else
        let tInspect: CFAbsoluteTime = 0
#endif
        if let fastMarked = readerDocumentHTMLByInstallingOwnershipMarker(
            fast: fast,
            documentHTML: documentHTML,
            segmentSidecar: segmentSidecar,
            expectedSourceVisibleTextDigest: expectedSourceVisibleTextDigest,
            sidecarGroup: sidecarGroup,
            sidecarBox: sidecarBox,
            coldTrace: coldTrace,
            t0: t0,
            tInspect: tInspect
        ) {
            return fastMarked
        }
    }

    guard let html = String(data: documentHTML, encoding: .utf8),
          let document = try? SwiftSoup.parse(html) else {
        return nil
    }
#if DEBUG
    let tParse = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
    let inspection = inspectReaderDocument(document, includeSourceVisibleTextDigest: true)
#if DEBUG
    let tInspect = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
    guard let documentSegmentIdentifiers = inspection.segmentIdentifiers,
          inspection.hasCompleteJapaneseCoverage,
          inspection.sourceVisibleTextDigest == expectedSourceVisibleTextDigest,
          let coverageDigest = inspection.coverageDigest,
          !inspection.hasCanonicalSidecar else {
        return nil
    }
    let existingMarkers = inspection.transportMarkers
    guard !segmentSidecar.isEmpty else {
        guard documentSegmentIdentifiers.isEmpty,
              inspection.sentenceOwnershipValid else { return nil }
        if existingMarkers.count == 1,
           let marker = existingMarkers.first,
           readerSegmentFreeTransportMarkerIsValid(marker, inspection: inspection) {
            return documentHTML
        }
        guard existingMarkers.isEmpty else { return nil }
        return readerDocumentHTMLByInsertingOwnershipMarker(
            readerPretransformedEbookOwnershipMarker(
                segmentSidecar: segmentSidecar,
                segmentCount: 0,
                sentenceCount: inspection.sentenceCount,
                coverageDigest: coverageDigest
            ),
            into: documentHTML,
            segmentSidecar: segmentSidecar,
            expectsSegments: false,
            verifiedInspection: inspection,
            verifiedDocumentSegmentIdentifiers: documentSegmentIdentifiers
        )
    }
    let resolvedProjections: [ReaderSegmentSidecarIdentityProjection]?
    if let sidecarGroup, let sidecarBox {
        sidecarGroup.wait()
        if let prevalidated = sidecarBox.result,
           prevalidated.projections.count == documentSegmentIdentifiers.count {
            let documentIdentifierSet = Set(documentSegmentIdentifiers)
            if documentIdentifierSet.count == documentSegmentIdentifiers.count,
               prevalidated.identifiers == documentIdentifierSet,
               prevalidated.projections.map(\.runtimeIdentifier) == documentSegmentIdentifiers {
                resolvedProjections = prevalidated.projections
            } else {
                resolvedProjections = nil
            }
        } else {
            resolvedProjections = nil
        }
    } else {
        resolvedProjections = validatedReaderSegmentSidecarIdentityProjections(
            segmentSidecar,
            generatedSegmentIdentifiers: documentSegmentIdentifiers
        )
    }
    guard !documentSegmentIdentifiers.isEmpty,
          let projections = resolvedProjections,
          readerSegmentSidecarProjectionsMatchInspection(projections, inspection: inspection),
          inspection.sentenceCount > 0,
          inspection.sentenceOwnershipValid else {
        return nil
    }
    if existingMarkers.count == 1,
       let existingMarker = existingMarkers.first,
       readerPretransformedEbookTransportMarkerIsValid(
           existingMarker,
           segmentSidecar: segmentSidecar,
           inspection: inspection,
           documentSegmentIdentifiers: documentSegmentIdentifiers,
           prevalidatedProjections: projections
       ) {
        return documentHTML
    }
    guard existingMarkers.isEmpty else { return nil }

    let marker = readerPretransformedEbookOwnershipMarker(
        segmentSidecar: segmentSidecar,
        segmentCount: projections.count,
        sentenceCount: inspection.sentenceCount,
        coverageDigest: coverageDigest
    )
#if DEBUG
    let tBeforeInsert = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
    let marked = readerDocumentHTMLByInsertingOwnershipMarker(
        marker,
        into: documentHTML,
        segmentSidecar: segmentSidecar,
        expectsSegments: true,
        verifiedInspection: inspection,
        verifiedDocumentSegmentIdentifiers: documentSegmentIdentifiers,
        verifiedProjections: projections
    )
#if DEBUG
    if coldTrace {
        let tEnd = CFAbsoluteTimeGetCurrent()
        let ms = { (d: Double) in Int((d * 1000).rounded()) }
        print("[COLD-PERF] proofComplete parse=\(ms(tParse - t0))ms inspect=\(ms(tInspect - tParse))ms sidecar=\(ms(tBeforeInsert - tInspect))ms insert=\(ms(tEnd - tBeforeInsert))ms total=\(ms(tEnd - t0))ms")
    }
#endif
    return marked
}

private func readerHeadSliceAllowsIsolatedMarkerVerification(
    in originalHTML: Data,
    insertionIndex: Data.Index
) -> Data.Index? {
    guard let headTagEnd = openingElementTagEnd(named: "head", in: originalHTML),
          headTagEnd == insertionIndex,
          let bodyTagStart = openingElementTagStart(named: "body", in: originalHTML),
          bodyTagStart >= insertionIndex else {
        return nil
    }
    let headPrefix = originalHTML[..<bodyTagStart]
    guard let headPrefixText = String(data: headPrefix, encoding: .utf8) else {
        return nil
    }
    let lowered = headPrefixText.lowercased()
    for forbidden in ["<!--", "<![", "<script", "<m-m", "<m-s", "<template", "<noscript", "<iframe", "<textarea", "<xmp", "<plaintext"] {
        if lowered.contains(forbidden) {
            return nil
        }
    }
    return bodyTagStart
}

private func openingElementTagStart(named expectedName: String, in html: Data) -> Data.Index? {
    let expected = Array(expectedName.utf8)
    let expectedCount = expected.count
    let offset: Int? = html.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let count = rawBuf.count
        var cursor = 0
        while cursor < count {
            guard let ltPtr = memchr(base + cursor, 0x3C, count - cursor) else { return nil }
            let pos = UnsafePointer(ltPtr.assumingMemoryBound(to: UInt8.self)) - base
            let nameStart = pos + 1
            let nameEnd = nameStart + expectedCount
            if nameEnd < count, isReaderTagBoundary(base[nameEnd]) {
                var matched = true
                for i in 0..<expectedCount {
                    let b = base[nameStart + i]
                    let lowered = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                    if lowered != expected[i] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return pos
                }
            }
            cursor = pos + 1
        }
        return nil
    }
    return offset.map { html.index(html.startIndex, offsetBy: $0) }
}

private func readerDocumentHTMLByInsertingOwnershipMarker(
    _ marker: Data,
    into documentHTML: Data,
    segmentSidecar: Data,
    expectsSegments: Bool,
    verifiedInspection: ReaderDocumentInspection? = nil,
    verifiedDocumentSegmentIdentifiers: [String]? = nil,
    verifiedProjections: [ReaderSegmentSidecarIdentityProjection]? = nil
) -> Data? {
    guard let insertionIndex = readerOwnershipMarkerInsertionIndex(in: documentHTML) else {
        return nil
    }
    var markedDocumentHTML = Data()
    markedDocumentHTML.reserveCapacity(documentHTML.count + marker.count)
    markedDocumentHTML.append(documentHTML[..<insertionIndex])
    markedDocumentHTML.append(marker)
    markedDocumentHTML.append(documentHTML[insertionIndex...])

    // Fast path: when inserting directly after a clean <head> strictly before <body>,
    // verify the spliced <head> slice with SwiftSoup (~1KB) instead of re-parsing the
    // entire multi-megabyte body that was just parsed and validated above.
    if let verifiedInspection,
       let verifiedDocumentSegmentIdentifiers,
       let originalBodyStart = readerHeadSliceAllowsIsolatedMarkerVerification(
           in: documentHTML,
           insertionIndex: insertionIndex
       ) {
        let markedBodyStart = markedDocumentHTML.index(
            markedDocumentHTML.startIndex,
            offsetBy: documentHTML.distance(from: documentHTML.startIndex, to: originalBodyStart) + marker.count
        )
        if let markedHeadHTML = String(data: markedDocumentHTML[..<markedBodyStart], encoding: .utf8),
           let markedHeadDoc = try? SwiftSoup.parse(markedHeadHTML + "<body></body></html>"),
           markedHeadDoc.body()?.childNodeSize() == 0,
           (try? markedHeadDoc.select("m-m, m-s, script#mnb-segment-metadata").isEmpty()) == true {
            let headMarkers = readerPretransformedEbookTransportMarkers(in: markedHeadDoc)
            if headMarkers.count == 1, let installedMarker = headMarkers.first {
                let markerIsValid = expectsSegments
                    ? readerPretransformedEbookTransportMarkerIsValid(
                        installedMarker,
                        segmentSidecar: segmentSidecar,
                        inspection: verifiedInspection,
                        documentSegmentIdentifiers: verifiedDocumentSegmentIdentifiers,
                        prevalidatedProjections: verifiedProjections
                    )
                    : verifiedDocumentSegmentIdentifiers.isEmpty
                        && readerSegmentFreeTransportMarkerIsValid(
                            installedMarker,
                            inspection: verifiedInspection
                        )
                if markerIsValid {
                    return markedDocumentHTML
                }
            }
        }
    }

    guard let markedHTML = String(data: markedDocumentHTML, encoding: .utf8),
          let markedDocument = try? SwiftSoup.parse(markedHTML) else {
        return nil
    }
    let markedInspection = inspectReaderDocument(markedDocument, includeSourceVisibleTextDigest: false)
    guard let markedIdentifiers = markedInspection.segmentIdentifiers,
          markedInspection.transportMarkers.count == 1,
          let installedMarker = markedInspection.transportMarkers.first else {
        return nil
    }
    let markerIsValid = expectsSegments
        ? readerPretransformedEbookTransportMarkerIsValid(
            installedMarker,
            segmentSidecar: segmentSidecar,
            inspection: markedInspection,
            documentSegmentIdentifiers: markedIdentifiers
        )
        : markedIdentifiers.isEmpty
            && readerSegmentFreeTransportMarkerIsValid(
                installedMarker,
                inspection: markedInspection
            )
    guard markerIsValid else { return nil }
    return markedDocumentHTML
}

private let readerCoverageExcludedElementNames: Set<String> = [
    "script", "style", "rt", "rp", "template", "noscript",
]

func readerVisibleSourceTextDigest(_ document: SwiftSoup.Document) -> String? {
    guard let body = document.body() else { return nil }
    var hasher = SHA256()
    do {
        try readerHashVisibleSourceTextBytes(body, into: &hasher)
    } catch {
        return nil
    }
    return readerSHA256Hex(hasher.finalize())
}

private func readerHashCoverageBytes(_ bytes: [UInt8], into hasher: inout SHA256) {
    var length = UInt64(bytes.count).littleEndian
    withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
    if !bytes.isEmpty {
        bytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    }
}

private func readerHashVisibleSourceTextBytes(_ node: Node, into hasher: inout SHA256) throws {
    if let text = node as? TextNode {
        let utf8 = text.getWholeTextUTF8()
        if !utf8.isEmpty {
            utf8.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        }
        return
    }
    // Fresh native EPUB fragments are retained as raw markup until transport
    // serialization. Read the same visible text as the parsed cache-hit path;
    // ignoring DataNodes binds the completion proof to an empty source instead.
    if let rawMarkup = node as? DataNode {
        let rawBytes = rawMarkup.getWholeDataUTF8()
        if readerFastHashGeneratedDataNodeVisibleText(rawBytes, into: &hasher) {
            return
        }
        let fragments = try SwiftSoup.Parser.parseFragment(
            rawBytes,
            rawMarkup.parent() as? Element,
            rawMarkup.getBaseUriUTF8()
        )
        for fragment in fragments {
            try readerHashVisibleSourceTextBytes(fragment, into: &hasher)
        }
        return
    }
    if let element = node as? Element {
        let tagName = element.tagNameNormal()
        if readerCoverageExcludedElementNames.contains(tagName) {
            return
        }
        if tagName == "ruby", !readerRubyIsGenerated(element) {
            readerHashCoverageField("#source-ruby", into: &hasher)
            readerHashCoverageField(
                readerSourceTextExcludingRubyAnnotations(element),
                into: &hasher
            )
            readerHashSourceRubyAnnotationBytes(element, into: &hasher)
        }
    }
    for child in node.getChildNodes() {
        try readerHashVisibleSourceTextBytes(child, into: &hasher)
    }
}

/// Fast UTF-8 scanner for generated reader markup `DataNode`s that produces the
/// exact same visible-text SHA-256 bytes as `SwiftSoup.Parser.parseFragment`
/// followed by `readerHashVisibleSourceTextBytes`. Returns `false` (falling
/// back to SwiftSoup) whenever it encounters source `<ruby>` (non-`mnb-gen`),
/// comments/declarations/PIs, excluded non-ruby tags (`script`/`style`/
/// `template`/`noscript`), or non-basic HTML entities.
private func readerFastHashGeneratedDataNodeVisibleText(
    _ bytes: [UInt8],
    into hasher: inout SHA256
) -> Bool {
    let count = bytes.count
    guard count > 0 else { return true }
    return bytes.withUnsafeBufferPointer { buf -> Bool in
        guard let base = buf.baseAddress else { return true }
        // Match SwiftSoup's HTML5 input stream preprocessing (NUL handling & CR/CRLF normalization).
        if memchr(base, 0x00, count) != nil || memchr(base, 0x0D, count) != nil {
            return false
        }
        var candidateHasher = hasher
        var index = 0
        var textRunStart = 0
        var excludedRubyAnnotationDepth = 0

        @inline(__always)
        func lowerASCII(_ b: UInt8) -> UInt8 {
            (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
        }

        @inline(__always)
        func matchTag2(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8) -> Bool {
            len == 2 && lowerASCII(base[start]) == c0 && lowerASCII(base[start + 1]) == c1
        }

        @inline(__always)
        func matchTag3(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8) -> Bool {
            len == 3
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
        }

        @inline(__always)
        func matchTag4(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8) -> Bool {
            len == 4
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
        }

        @inline(__always)
        func matchTag5(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8, _ c4: UInt8) -> Bool {
            len == 5
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
                && lowerASCII(base[start + 4]) == c4
        }

        @inline(__always)
        func matchTag6(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8, _ c4: UInt8, _ c5: UInt8) -> Bool {
            len == 6
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
                && lowerASCII(base[start + 4]) == c4
                && lowerASCII(base[start + 5]) == c5
        }

        @inline(__always)
        func matchTag7(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8, _ c4: UInt8, _ c5: UInt8, _ c6: UInt8) -> Bool {
            len == 7
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
                && lowerASCII(base[start + 4]) == c4
                && lowerASCII(base[start + 5]) == c5
                && lowerASCII(base[start + 6]) == c6
        }

        @inline(__always)
        func matchTag8(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8, _ c4: UInt8, _ c5: UInt8, _ c6: UInt8, _ c7: UInt8) -> Bool {
            len == 8
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
                && lowerASCII(base[start + 4]) == c4
                && lowerASCII(base[start + 5]) == c5
                && lowerASCII(base[start + 6]) == c6
                && lowerASCII(base[start + 7]) == c7
        }

        @inline(__always)
        func matchTag9(_ start: Int, _ len: Int, _ c0: UInt8, _ c1: UInt8, _ c2: UInt8, _ c3: UInt8, _ c4: UInt8, _ c5: UInt8, _ c6: UInt8, _ c7: UInt8, _ c8: UInt8) -> Bool {
            len == 9
                && lowerASCII(base[start]) == c0
                && lowerASCII(base[start + 1]) == c1
                && lowerASCII(base[start + 2]) == c2
                && lowerASCII(base[start + 3]) == c3
                && lowerASCII(base[start + 4]) == c4
                && lowerASCII(base[start + 5]) == c5
                && lowerASCII(base[start + 6]) == c6
                && lowerASCII(base[start + 7]) == c7
                && lowerASCII(base[start + 8]) == c8
        }

        enum GeneratedRubyClassification {
            case generated
            case source
            case ambiguous
        }

        @inline(__always)
        func isAttrWhitespace(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
        }

        @inline(__always)
        func classifyGeneratedRubyAttributes(from start: Int, to end: Int) -> GeneratedRubyClassification {
            // Match `readerRubyIsGenerated` semantics exactly:
            //   ruby.hasClass("mnb-gen") || ruby.attr("data-mnb-generated") == "true"
            // Fall back to SwiftSoup (.ambiguous) on entities, duplicate target attrs,
            // or malformed/ambiguous attribute syntax.
            var pos = start
            while pos < end {
                let b = base[pos]
                if b == 0x26 || b == 0x3C { return .ambiguous } // '&' or '<'
                pos += 1
            }
            var seenClass = false
            var seenGeneratedAttr = false
            var isGenerated = false
            pos = start
            while pos < end {
                while pos < end && (isAttrWhitespace(base[pos]) || base[pos] == 0x2F) {
                    pos += 1
                }
                guard pos < end else { break }
                let attrNameStart = pos
                while pos < end {
                    let c = base[pos]
                    if isAttrWhitespace(c) || c == 0x3D || c == 0x2F { break }
                    pos += 1
                }
                let attrNameLen = pos - attrNameStart
                guard attrNameLen > 0 else { return .ambiguous }
                let isClassAttr = attrNameLen == 5 && matchTag5(attrNameStart, 5, 0x63, 0x6C, 0x61, 0x73, 0x73) // class
                let isDataGeneratedAttr: Bool = attrNameLen == 18
                    && lowerASCII(base[attrNameStart]) == 0x64 // d
                    && lowerASCII(base[attrNameStart + 1]) == 0x61 // a
                    && lowerASCII(base[attrNameStart + 2]) == 0x74 // t
                    && lowerASCII(base[attrNameStart + 3]) == 0x61 // a
                    && base[attrNameStart + 4] == 0x2D // -
                    && lowerASCII(base[attrNameStart + 5]) == 0x6D // m
                    && lowerASCII(base[attrNameStart + 6]) == 0x6E // n
                    && lowerASCII(base[attrNameStart + 7]) == 0x62 // b
                    && base[attrNameStart + 8] == 0x2D // -
                    && lowerASCII(base[attrNameStart + 9]) == 0x67 // g
                    && lowerASCII(base[attrNameStart + 10]) == 0x65 // e
                    && lowerASCII(base[attrNameStart + 11]) == 0x6E // n
                    && lowerASCII(base[attrNameStart + 12]) == 0x65 // e
                    && lowerASCII(base[attrNameStart + 13]) == 0x72 // r
                    && lowerASCII(base[attrNameStart + 14]) == 0x61 // a
                    && lowerASCII(base[attrNameStart + 15]) == 0x74 // t
                    && lowerASCII(base[attrNameStart + 16]) == 0x65 // e
                    && lowerASCII(base[attrNameStart + 17]) == 0x64 // d

                while pos < end && isAttrWhitespace(base[pos]) {
                    pos += 1
                }
                var valStart = pos
                var valEnd = pos
                if pos < end && base[pos] == 0x3D { // '='
                    pos += 1
                    while pos < end && isAttrWhitespace(base[pos]) {
                        pos += 1
                    }
                    if pos < end && (base[pos] == 0x22 || base[pos] == 0x27) {
                        let q = base[pos]
                        pos += 1
                        valStart = pos
                        while pos < end && base[pos] != q {
                            pos += 1
                        }
                        guard pos < end else { return .ambiguous }
                        valEnd = pos
                        pos += 1
                    } else {
                        valStart = pos
                        while pos < end && !isAttrWhitespace(base[pos]) {
                            if base[pos] == 0x22 || base[pos] == 0x27 { return .ambiguous }
                            pos += 1
                        }
                        valEnd = pos
                    }
                }
                if isClassAttr {
                    if seenClass { return .ambiguous }
                    seenClass = true
                    var tPos = valStart
                    while tPos < valEnd {
                        while tPos < valEnd && isAttrWhitespace(base[tPos]) { tPos += 1 }
                        let tokStart = tPos
                        while tPos < valEnd && !isAttrWhitespace(base[tPos]) { tPos += 1 }
                        if tPos - tokStart == 7
                            && lowerASCII(base[tokStart]) == 0x6D
                            && lowerASCII(base[tokStart + 1]) == 0x6E
                            && lowerASCII(base[tokStart + 2]) == 0x62
                            && base[tokStart + 3] == 0x2D
                            && lowerASCII(base[tokStart + 4]) == 0x67
                            && lowerASCII(base[tokStart + 5]) == 0x65
                            && lowerASCII(base[tokStart + 6]) == 0x6E {
                            isGenerated = true
                        }
                    }
                } else if isDataGeneratedAttr {
                    if seenGeneratedAttr { return .ambiguous }
                    seenGeneratedAttr = true
                    if valEnd - valStart == 4
                        && base[valStart] == 0x74
                        && base[valStart + 1] == 0x72
                        && base[valStart + 2] == 0x75
                        && base[valStart + 3] == 0x65 {
                        isGenerated = true
                    }
                }
            }
            return isGenerated ? .generated : .source
        }

        @inline(__always)
        func decodeEntity(from ampIndex: Int) -> (bytes: [UInt8], nextIndex: Int)? {
            var semi = ampIndex + 1
            let maxSemi = min(count, ampIndex + 12)
            while semi < maxSemi && base[semi] != 0x3B && base[semi] != 0x26 && base[semi] != 0x3C {
                semi += 1
            }
            guard semi < maxSemi, base[semi] == 0x3B else { return nil }
            let eStart = ampIndex + 1
            let eLen = semi - eStart
            if eLen == 2 && base[eStart] == 0x6C && base[eStart + 1] == 0x74 { return ([0x3C], semi + 1) } // lt
            if eLen == 2 && base[eStart] == 0x67 && base[eStart + 1] == 0x74 { return ([0x3E], semi + 1) } // gt
            if eLen == 3 && base[eStart] == 0x61 && base[eStart + 1] == 0x6D && base[eStart + 2] == 0x70 { return ([0x26], semi + 1) } // amp
            if eLen == 4 && base[eStart] == 0x71 && base[eStart + 1] == 0x75 && base[eStart + 2] == 0x6F && base[eStart + 3] == 0x74 { return ([0x22], semi + 1) } // quot
            if eLen == 4 && base[eStart] == 0x61 && base[eStart + 1] == 0x70 && base[eStart + 2] == 0x6F && base[eStart + 3] == 0x73 { return ([0x27], semi + 1) } // apos
            if eLen == 4 && base[eStart] == 0x6E && base[eStart + 1] == 0x62 && base[eStart + 2] == 0x73 && base[eStart + 3] == 0x70 { return ([0xC2, 0xA0], semi + 1) } // nbsp
            if eLen >= 2 && base[eStart] == 0x23 { // numeric entity
                var codePoint: UInt32 = 0
                if base[eStart + 1] == 0x78 || base[eStart + 1] == 0x58 { // hex &#x...;
                    guard eLen >= 3 else { return nil }
                    for p in (eStart + 2)..<semi {
                        let c = base[p]
                        let digit: UInt32
                        if c >= 0x30 && c <= 0x39 { digit = UInt32(c - 0x30) }
                        else if c >= 0x61 && c <= 0x66 { digit = UInt32(c - 0x61 + 10) }
                        else if c >= 0x41 && c <= 0x46 { digit = UInt32(c - 0x41 + 10) }
                        else { return nil }
                        codePoint = codePoint &* 16 &+ digit
                        if codePoint > 0x10FFFF { return nil }
                    }
                } else { // decimal &#...;
                    for p in (eStart + 1)..<semi {
                        let c = base[p]
                        guard c >= 0x30 && c <= 0x39 else { return nil }
                        codePoint = codePoint &* 10 &+ UInt32(c - 0x30)
                        if codePoint > 0x10FFFF { return nil }
                    }
                }
                // Reject 0 and Windows-1252 remapped control range (0x80...0x9F) so HTML5 replacement matches SwiftSoup.
                guard codePoint > 0, !(codePoint >= 0x80 && codePoint <= 0x9F),
                      let scalar = UnicodeScalar(codePoint) else { return nil }
                return (Array(String(scalar).utf8), semi + 1)
            }
            return nil
        }

        var inSourceRuby = false
        var sourceRubyAnnotationTag: UInt8 = 0 // 0=none, 1=rt, 2=rp
        var sourceRubyBaseBytes = [UInt8]()
        var sourceRubyCurrentAnnotationBytes = [UInt8]()
        var sourceRubyAnnotations = [(isRT: Bool, bytes: [UInt8])]()

        @inline(__always)
        func flushRun(upTo end: Int) {
            guard end > textRunStart else { return }
            if inSourceRuby {
                let slice = UnsafeBufferPointer(start: base + textRunStart, count: end - textRunStart)
                if sourceRubyAnnotationTag == 0 {
                    sourceRubyBaseBytes.append(contentsOf: slice)
                } else {
                    sourceRubyCurrentAnnotationBytes.append(contentsOf: slice)
                }
            } else if excludedRubyAnnotationDepth == 0 {
                candidateHasher.update(bufferPointer: UnsafeRawBufferPointer(start: base + textRunStart, count: end - textRunStart))
            }
        }

        while index < count {
            let byte = base[index]
            if byte == 0x3C { // '<'
                flushRun(upTo: index)
                guard index + 1 < count else { return false }
                let next = base[index + 1]
                if next == 0x21 || next == 0x3F { return false }
                let isClosing = next == 0x2F
                var cursor = isClosing ? (index + 2) : (index + 1)
                let nameStart = cursor
                while cursor < count {
                    let c = base[cursor]
                    if c == 0x20 || c == 0x3E || c == 0x2F || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C {
                        break
                    }
                    cursor += 1
                }
                let nameLen = cursor - nameStart
                guard nameLen > 0 else { return false }

                var tagEnd = cursor
                var quote: UInt8 = 0
                while tagEnd < count {
                    let c = base[tagEnd]
                    if quote != 0 {
                        if c == quote { quote = 0 }
                    } else if c == 0x3E {
                        break
                    } else if c == 0x3C {
                        return false
                    } else if c == 0x22 || c == 0x27 {
                        quote = c
                    }
                    tagEnd += 1
                }
                guard tagEnd < count, quote == 0 else { return false }
                let isSelfClosing = !isClosing && tagEnd > cursor && base[tagEnd - 1] == 0x2F

                if nameLen == 2 {
                    let isRT = matchTag2(nameStart, 2, 0x72, 0x74)
                    let isRP = !isRT && matchTag2(nameStart, 2, 0x72, 0x70)
                    if isRT || isRP {
                        if inSourceRuby {
                            let tagCode: UInt8 = isRT ? 1 : 2
                            if isClosing {
                                guard sourceRubyAnnotationTag == tagCode else { return false }
                                sourceRubyAnnotations.append((isRT: isRT, bytes: sourceRubyCurrentAnnotationBytes))
                                sourceRubyCurrentAnnotationBytes.removeAll(keepingCapacity: true)
                                sourceRubyAnnotationTag = 0
                            } else if isSelfClosing {
                                return false
                            } else {
                                guard sourceRubyAnnotationTag == 0 else { return false }
                                sourceRubyAnnotationTag = tagCode
                            }
                        } else {
                            if isClosing {
                                if excludedRubyAnnotationDepth == 0 { return false }
                                excludedRubyAnnotationDepth -= 1
                            } else if isSelfClosing {
                                return false
                            } else {
                                excludedRubyAnnotationDepth += 1
                            }
                        }
                    }
                } else if nameLen == 3 {
                    if matchTag3(nameStart, 3, 0x78, 0x6D, 0x70) // xmp
                        || matchTag3(nameStart, 3, 0x70, 0x72, 0x65) { // pre
                        return false
                    }
                } else if nameLen == 4 {
                    if matchTag4(nameStart, 4, 0x72, 0x75, 0x62, 0x79) { // ruby
                        if isClosing {
                            if inSourceRuby {
                                guard sourceRubyAnnotationTag == 0 else { return false }
                                readerHashCoverageField("#source-ruby", into: &candidateHasher)
                                readerHashCoverageBytes(sourceRubyBaseBytes, into: &candidateHasher)
                                for annotation in sourceRubyAnnotations {
                                    readerHashCoverageField(annotation.isRT ? "rt" : "rp", into: &candidateHasher)
                                    readerHashCoverageBytes(annotation.bytes, into: &candidateHasher)
                                }
                                if !sourceRubyBaseBytes.isEmpty {
                                    sourceRubyBaseBytes.withUnsafeBytes { candidateHasher.update(bufferPointer: $0) }
                                }
                                sourceRubyBaseBytes.removeAll(keepingCapacity: true)
                                sourceRubyAnnotations.removeAll(keepingCapacity: true)
                                inSourceRuby = false
                            }
                        } else if isSelfClosing {
                            return false
                        } else {
                            switch classifyGeneratedRubyAttributes(from: cursor, to: tagEnd) {
                            case .ambiguous:
                                return false
                            case .source:
                                guard !inSourceRuby, excludedRubyAnnotationDepth == 0 else {
                                    return false
                                }
                                inSourceRuby = true
                                sourceRubyAnnotationTag = 0
                                sourceRubyBaseBytes.removeAll(keepingCapacity: true)
                                sourceRubyCurrentAnnotationBytes.removeAll(keepingCapacity: true)
                                sourceRubyAnnotations.removeAll(keepingCapacity: true)
                            case .generated:
                                if inSourceRuby {
                                    // Nested generated ruby inside source ruby: fall back to SwiftSoup.
                                    return false
                                }
                            }
                        }
                    }
                } else if nameLen == 5 {
                    if matchTag5(nameStart, 5, 0x73, 0x74, 0x79, 0x6C, 0x65) // style
                        || matchTag5(nameStart, 5, 0x74, 0x69, 0x74, 0x6C, 0x65) { // title
                        return false
                    }
                } else if nameLen == 6 {
                    if matchTag6(nameStart, 6, 0x73, 0x63, 0x72, 0x69, 0x70, 0x74) // script
                        || matchTag6(nameStart, 6, 0x69, 0x66, 0x72, 0x61, 0x6D, 0x65) { // iframe
                        return false
                    }
                } else if nameLen == 7 {
                    if matchTag7(nameStart, 7, 0x6E, 0x6F, 0x65, 0x6D, 0x62, 0x65, 0x64) // noembed
                        || matchTag7(nameStart, 7, 0x6C, 0x69, 0x73, 0x74, 0x69, 0x6E, 0x67) { // listing
                        return false
                    }
                } else if nameLen == 8 {
                    if matchTag8(nameStart, 8, 0x74, 0x65, 0x6D, 0x70, 0x6C, 0x61, 0x74, 0x65) // template
                        || matchTag8(nameStart, 8, 0x6E, 0x6F, 0x73, 0x63, 0x72, 0x69, 0x70, 0x74) // noscript
                        || matchTag8(nameStart, 8, 0x74, 0x65, 0x78, 0x74, 0x61, 0x72, 0x65, 0x61) // textarea
                        || matchTag8(nameStart, 8, 0x6E, 0x6F, 0x66, 0x72, 0x61, 0x6D, 0x65, 0x73) { // noframes
                        return false
                    }
                } else if nameLen == 9 {
                    if matchTag9(nameStart, 9, 0x70, 0x6C, 0x61, 0x69, 0x6E, 0x74, 0x65, 0x78, 0x74) { return false } // plaintext
                }
                index = tagEnd + 1
                textRunStart = index
                continue
            }
            if byte == 0x26 && (inSourceRuby || excludedRubyAnnotationDepth == 0) { // '&'
                flushRun(upTo: index)
                guard let decoded = decodeEntity(from: index) else { return false }
                if inSourceRuby {
                    if sourceRubyAnnotationTag == 0 {
                        sourceRubyBaseBytes.append(contentsOf: decoded.bytes)
                    } else {
                        sourceRubyCurrentAnnotationBytes.append(contentsOf: decoded.bytes)
                    }
                } else {
                    decoded.bytes.withUnsafeBytes { candidateHasher.update(bufferPointer: $0) }
                }
                index = decoded.nextIndex
                textRunStart = index
                continue
            }
            index += 1
        }
        guard excludedRubyAnnotationDepth == 0, !inSourceRuby else { return false }
        flushRun(upTo: count)
        hasher = candidateHasher
        return true
    }
}

private func readerRubyIsGenerated(_ ruby: Element) -> Bool {
    (try? ruby.hasClass("mnb-gen")) == true
        || (try? ruby.attr("data-mnb-generated")) == "true"
}

private func readerHashSourceRubyAnnotationBytes(
    _ node: Node,
    into hasher: inout SHA256
) {
    if let element = node as? Element {
        let tagName = element.tagName().lowercased()
        if tagName == "rt" || tagName == "rp" {
            readerHashCoverageField(tagName, into: &hasher)
            readerHashCoverageField(
                readerRubyAnnotationText(element),
                into: &hasher
            )
            return
        }
    }
    for index in 0..<node.childNodeSize() {
        readerHashSourceRubyAnnotationBytes(node.childNode(index), into: &hasher)
    }
}

private func readerRubyAnnotationText(_ node: Node) -> String {
    if let text = node as? TextNode {
        return text.getWholeText()
    }
    var result = ""
    for index in 0..<node.childNodeSize() {
        result += readerRubyAnnotationText(node.childNode(index))
    }
    return result
}

private func readerTextContainsJapaneseLanguageScalar(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
        switch scalar.value {
        case 0x3005...0x3007, 0x3031...0x3035, 0x303B,
             0x3040...0x30FF, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xF900...0xFAFF, 0xFF66...0xFF9F,
             0x1AFF0...0x1AFFF, 0x1B000...0x1B12F,
             0x20000...0x3134F:
            true
        default:
            false
        }
    }
}

private func readerSegmentFreeTransportMarkerIsValid(
    _ marker: Element,
    inspection: ReaderDocumentInspection
) -> Bool {
    guard (try? marker.attr("data-mnb-pretransformed-ebook")) == "true",
          (try? marker.attr("data-mnb-sidecar-schema-version"))
            == String(ReaderCompactSegmentSidecarSchema.currentVersion),
          (try? marker.attr("data-mnb-sidecar-contract-version"))
            == String(ReaderPretransformedEbookSidecarContract.contractVersion),
          (try? marker.attr("data-mnb-sidecar-revision"))
            == String(stableHash(data: Data()), radix: 16, uppercase: true),
          (try? marker.attr("data-mnb-sidecar-segment-count")) == "0",
          let coverageDigest = inspection.coverageDigest,
          (try? marker.attr(ReaderPretransformedEbookSidecarContract.coverageDigestAttribute))
            == coverageDigest,
          let sentenceCountValue = try? marker.attr("data-mnb-sidecar-sentence-count"),
          let sentenceCount = exactNonnegativeDecimalInteger(sentenceCountValue),
          inspection.sentenceCount == sentenceCount,
          inspection.sentenceOwnershipValid else {
        return false
    }
    return true
}

private func readerDocumentContainsForbiddenHeadElements(_ document: SwiftSoup.Document) -> Bool {
    var stack: [Node] = [document]
    stack.reserveCapacity(16)
    while let node = stack.popLast() {
        if let element = node as? Element {
            let tag = element.tagNameNormal()
            if tag == "m-m" || tag == "m-s"
                || (tag == "script" && (try? element.attr("id")) == "mnb-segment-metadata") {
                return true
            }
        }
        let childCount = node.childNodeSize()
        if childCount > 0 {
            for i in 0..<childCount {
                stack.append(node.childNode(i))
            }
        }
    }
    return false
}

private func readerPretransformedEbookOwnershipMarker(
    segmentSidecar: Data,
    segmentCount: Int,
    sentenceCount: Int,
    coverageDigest: String,
    precomputedRevisionHex: String? = nil
) -> Data {
    let revisionHex = precomputedRevisionHex ?? String(stableHash(data: segmentSidecar), radix: 16, uppercase: true)
    return Data("""
    <meta name="\(ReaderPretransformedEbookSidecarContract.transportMarkerName)" data-mnb-pretransformed-ebook="true" data-mnb-sidecar-schema-version="\(ReaderCompactSegmentSidecarSchema.currentVersion)" data-mnb-sidecar-contract-version="\(ReaderPretransformedEbookSidecarContract.contractVersion)" data-mnb-sidecar-revision="\(revisionHex)" data-mnb-sidecar-segment-count="\(segmentCount)" data-mnb-sidecar-sentence-count="\(sentenceCount)" \(ReaderPretransformedEbookSidecarContract.coverageDigestAttribute)="\(coverageDigest)" />
    """.utf8)
}

private func readerOwnershipMarkerInsertionIndex(in html: Data) -> Data.Index? {
    for tagName in ["head", "body", "html"] {
        if let index = openingElementTagEnd(named: tagName, in: html) {
            return index
        }
    }
    return readerDocumentPreambleEndIndex(in: html)
}

private func openingElementTagEnd(named expectedName: String, in html: Data) -> Data.Index? {
    let expected = Array(expectedName.utf8)
    let expectedCount = expected.count
    let offset: Int? = html.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let count = rawBuf.count
        var cursor = 0
        while cursor < count {
            guard let ltPtr = memchr(base + cursor, 0x3C, count - cursor) else { return nil }
            let pos = UnsafePointer(ltPtr.assumingMemoryBound(to: UInt8.self)) - base
            let nameStart = pos + 1
            let nameEnd = nameStart + expectedCount
            if nameEnd < count, isReaderTagBoundary(base[nameEnd]) {
                var matched = true
                for i in 0..<expectedCount {
                    let b = base[nameStart + i]
                    let lowered = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                    if lowered != expected[i] {
                        matched = false
                        break
                    }
                }
                if matched {
                    var quote: UInt8 = 0
                    var tagCursor = nameEnd
                    while tagCursor < count {
                        let byte = base[tagCursor]
                        if quote != 0 {
                            if byte == quote { quote = 0 }
                        } else if byte == 0x22 || byte == 0x27 {
                            quote = byte
                        } else if byte == 0x3E {
                            return tagCursor + 1
                        }
                        tagCursor += 1
                    }
                    return nil
                }
            }
            cursor = pos + 1
        }
        return nil
    }
    return offset.map { html.index(html.startIndex, offsetBy: $0) }
}

private func asciiBytesEqualIgnoringCase(
    _ candidate: ArraySlice<UInt8>,
    _ expectedLowercase: [UInt8]
) -> Bool {
    guard candidate.count == expectedLowercase.count else { return false }
    return zip(candidate, expectedLowercase).allSatisfy { byte, expected in
        let lowered = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            ? byte + 32 : byte
        return lowered == expected
    }
}

private func isReaderTagBoundary(_ byte: UInt8) -> Bool {
    byte == UInt8(ascii: ">")
        || byte == UInt8(ascii: "/")
        || byte == UInt8(ascii: " ")
        || byte == UInt8(ascii: "\t")
        || byte == UInt8(ascii: "\n")
        || byte == UInt8(ascii: "\r")
}

private func readerPretransformedEbookTransportMarkers(
    in document: SwiftSoup.Document
) -> [Element] {
    ((try? document.getElementsByTag("meta").array()) ?? []).filter {
        (try? $0.attr("name"))
            == ReaderPretransformedEbookSidecarContract.transportMarkerName
    }
}

private func readerPretransformedEbookTransportMarkerIsValid(
    _ marker: Element,
    segmentSidecar: Data,
    inspection: ReaderDocumentInspection,
    documentSegmentIdentifiers: [String],
    prevalidatedProjections: [ReaderSegmentSidecarIdentityProjection]? = nil
) -> Bool {
    guard (try? marker.attr("data-mnb-pretransformed-ebook")) == "true",
          (try? marker.attr("data-mnb-sidecar-schema-version"))
            == String(ReaderCompactSegmentSidecarSchema.currentVersion),
          (try? marker.attr("data-mnb-sidecar-contract-version"))
            == String(ReaderPretransformedEbookSidecarContract.contractVersion),
          let coverageDigest = inspection.coverageDigest,
          (try? marker.attr(ReaderPretransformedEbookSidecarContract.coverageDigestAttribute))
            == coverageDigest,
          (try? marker.attr("data-mnb-sidecar-revision"))
            == String(stableHash(data: segmentSidecar), radix: 16, uppercase: true),
          let segmentCountValue = try? marker.attr("data-mnb-sidecar-segment-count"),
          let segmentCount = exactPositiveDecimalInteger(segmentCountValue),
          segmentCount == documentSegmentIdentifiers.count,
          let sentenceCountValue = try? marker.attr("data-mnb-sidecar-sentence-count"),
          let sentenceCount = exactPositiveDecimalInteger(sentenceCountValue),
          inspection.sentenceCount == sentenceCount,
          inspection.sentenceOwnershipValid else {
        return false
    }
    if let prevalidatedProjections {
        return prevalidatedProjections.count == segmentCount
    }
    guard let projections = validatedReaderSegmentSidecarIdentityProjections(
              segmentSidecar,
              generatedSegmentIdentifiers: documentSegmentIdentifiers
          ),
          projections.count == segmentCount else {
        return false
    }
    return readerSegmentSidecarProjectionsMatchInspection(projections, inspection: inspection)
}

private func readerSegmentSidecarProjectionsMatchInspection(
    _ projections: [ReaderSegmentSidecarIdentityProjection],
    inspection: ReaderDocumentInspection
) -> Bool {
    guard inspection.segmentRecords.count == projections.count else { return false }
    for (record, projection) in zip(inspection.segmentRecords, projections) {
        guard record.runtimeIdentifier == projection.runtimeIdentifier,
              record.sentenceIdentifier == projection.sentenceIdentifier,
              record.sentenceOwned,
              record.paragraphIdentifier == projection.paragraphIdentifier,
              canonicalReaderSegmentSurface(record.element) == projection.surfaceText else {
            return false
        }
    }
    return true
}

private func canonicalReaderSegmentSurface(_ segment: Element) -> String? {
    readerSourceTextExcludingRubyAnnotations(segment)
}

private func readerSourceTextExcludingRubyAnnotations(_ node: Node) -> String {
    var result = ""
    appendReaderSourceTextExcludingRubyAnnotations(node, into: &result)
    return result
}

private func appendReaderSourceTextExcludingRubyAnnotations(_ node: Node, into result: inout String) {
    if let element = node as? Element {
        let tagName = element.tagNameNormal()
        if tagName == "rt" || tagName == "rp" { return }
    }
    if let text = node as? TextNode {
        result += text.getWholeText()
        return
    }
    for index in 0..<node.childNodeSize() {
        appendReaderSourceTextExcludingRubyAnnotations(node.childNode(index), into: &result)
    }
}

private func exactPositiveDecimalInteger(_ value: String) -> Int? {
    guard let integer = exactNonnegativeDecimalInteger(value), integer > 0 else {
        return nil
    }
    return integer
}

private func exactNonnegativeDecimalInteger(_ value: String) -> Int? {
    guard !value.isEmpty,
          value.unicodeScalars.allSatisfy({
              $0.isASCII && CharacterSet.decimalDigits.contains($0)
          }),
          let integer = Int(value), integer >= 0, String(integer) == value else {
        return nil
    }
    return integer
}

/// Direct zero-`Codable` UTF-8 validator and identity extractor for canonical
/// compact segment sidecars. Validates all required tables (`j`, `n`, `s`, `ns`,
/// `p`, `h`, `x`, `sid`, `pid`, optional `res`/`f`), skips `"a"` aggregates and
/// `res` payloads iteratively at the byte level without allocating `[[Int]]` or
/// unused `[String]` tables, and returns `nil` on any escape/edge case so callers
/// fall back to `JSONSerialization` as the authoritative oracle.
private struct FastSidecarIdentityValidator {
    let base: UnsafePointer<UInt8>
    let count: Int
    var pos: Int = 0

    @inline(__always)
    mutating func skipWS() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                pos &+= 1
            } else {
                break
            }
        }
    }

    @inline(__always)
    mutating func consumeByte(_ expected: UInt8) -> Bool {
        skipWS()
        guard pos < count, base[pos] == expected else { return false }
        pos &+= 1
        return true
    }

    @inline(__always)
    mutating func consumeNull() -> Bool {
        skipWS()
        guard pos &+ 4 <= count,
              base[pos] == 0x6E,
              base[pos &+ 1] == 0x75,
              base[pos &+ 2] == 0x6C,
              base[pos &+ 3] == 0x6C else { return false }
        pos &+= 4
        return true
    }

    /// Scans a JSON string without escapes (returns `nil` on `\` or control bytes
    /// so any escaped string falls back cleanly to `JSONSerialization`).
    @inline(__always)
    mutating func parseUnescapedStringRange() -> Range<Int>? {
        skipWS()
        guard pos < count, base[pos] == 0x22 else { return nil }
        pos &+= 1
        let start = pos
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                let end = pos
                pos &+= 1
                return start..<end
            }
            if b == 0x5C || b < 0x20 { return nil }
            pos &+= 1
        }
        return nil
    }

    @inline(__always)
    func rangeEquals(_ range: Range<Int>, _ literal: StaticString) -> Bool {
        let len = range.count
        guard len == literal.utf8CodeUnitCount else { return false }
        return memcmp(base.advanced(by: range.lowerBound), literal.utf8Start, len) == 0
    }

    @inline(__always)
    func decodeString(_ range: Range<Int>) -> String {
        String(
            decoding: UnsafeBufferPointer(
                start: base.advanced(by: range.lowerBound),
                count: range.count
            ),
            as: UTF8.self
        )
    }

    @inline(__always)
    mutating func parseNonnegativeInt() -> Int? {
        skipWS()
        guard pos < count else { return nil }
        let first = base[pos]
        guard first >= 0x30 && first <= 0x39 else { return nil }
        if first == 0x30 {
            pos &+= 1
            if pos < count {
                let next = base[pos]
                if (next >= 0x30 && next <= 0x39) || next == 0x2E || next == 0x65 || next == 0x45 {
                    return nil
                }
            }
            return 0
        }
        var acc = Int(first &- 0x30)
        pos &+= 1
        var digits = 1
        while pos < count {
            let b = base[pos]
            if b >= 0x30 && b <= 0x39 {
                digits &+= 1
                guard digits <= 16 else { return nil }
                acc = acc &* 10 &+ Int(b &- 0x30)
                pos &+= 1
            } else if b == 0x2E || b == 0x65 || b == 0x45 {
                return nil
            } else {
                break
            }
        }
        return acc <= maximumExactJSONInteger ? acc : nil
    }

    @inline(__always)
    private static func hexDigitValue(_ b: UInt8) -> UInt16? {
        if b >= 0x30 && b <= 0x39 { return UInt16(b &- 0x30) }
        if b >= 0x41 && b <= 0x46 { return UInt16(b &- 0x41 &+ 10) }
        if b >= 0x61 && b <= 0x66 { return UInt16(b &- 0x61 &+ 10) }
        return nil
    }

    @inline(__always)
    private func parseHex4(at offset: Int) -> UInt16? {
        guard offset &+ 4 <= count,
              let h0 = Self.hexDigitValue(base[offset]),
              let h1 = Self.hexDigitValue(base[offset &+ 1]),
              let h2 = Self.hexDigitValue(base[offset &+ 2]),
              let h3 = Self.hexDigitValue(base[offset &+ 3]) else {
            return nil
        }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    @inline(__always)
    mutating func skipString() -> Bool {
        guard pos < count, base[pos] == 0x22 else { return false }
        pos &+= 1
        while pos < count {
            let ch = base[pos]
            if ch == 0x22 {
                pos &+= 1
                return true
            }
            if ch == 0x5C {
                pos &+= 1
                guard pos < count else { return false }
                switch base[pos] {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: // " \ / b f n r t
                    pos &+= 1
                case 0x75: // uXXXX
                    guard let codeUnit = parseHex4(at: pos &+ 1) else { return false }
                    pos &+= 5
                    if codeUnit >= 0xD800 && codeUnit <= 0xDBFF {
                        guard pos &+ 6 <= count,
                              base[pos] == 0x5C,
                              base[pos &+ 1] == 0x75,
                              let low = parseHex4(at: pos &+ 2),
                              low >= 0xDC00 && low <= 0xDFFF else {
                            return false
                        }
                        pos &+= 6
                    } else if codeUnit >= 0xDC00 && codeUnit <= 0xDFFF {
                        return false
                    }
                default:
                    return false
                }
                continue
            }
            if ch < 0x20 { return false }
            pos &+= 1
        }
        return false
    }

    @inline(__always)
    mutating func skipNumber() -> Bool {
        guard pos < count else { return false }
        if base[pos] == 0x2D {
            pos &+= 1
            guard pos < count else { return false }
        }
        let first = base[pos]
        var intDigits = 0
        if first == 0x30 {
            pos &+= 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                return false
            }
        } else if first >= 0x31 && first <= 0x39 {
            pos &+= 1
            intDigits = 1
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                intDigits &+= 1
                if intDigits > 308 { return false }
                pos &+= 1
            }
        } else {
            return false
        }
        if pos < count && base[pos] == 0x2E {
            pos &+= 1
            guard pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 else { return false }
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 { pos &+= 1 }
        }
        if pos < count && (base[pos] == 0x65 || base[pos] == 0x45) {
            pos &+= 1
            var isNegativeExp = false
            if pos < count && (base[pos] == 0x2B || base[pos] == 0x2D) {
                isNegativeExp = base[pos] == 0x2D
                pos &+= 1
            }
            guard pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 else { return false }
            while pos < count && base[pos] == 0x30 { pos &+= 1 }
            var expValue = 0
            while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                expValue = expValue &* 10 &+ Int(base[pos] &- 0x30)
                if expValue > 308 { return false }
                pos &+= 1
            }
            if !isNegativeExp && intDigits &+ expValue > 308 {
                return false
            }
        }
        return true
    }

    /// Strict iterative RFC 8259 JSON value skipper (handles nested objects/arrays
    /// without recursion overhead, returning `false` on any malformed escape,
    /// token, or delimiter so callers fall back to `JSONSerialization`).
    mutating func skipValue() -> Bool {
        // 64-bit nesting stack: bit=1 for '{', bit=0 for '['.
        var depth = 0
        var stack: UInt64 = 0

        while true {
            skipWS()
            guard pos < count else { return false }
            let b = base[pos]
            if b == 0x7B { // '{'
                guard depth < 64 else { return false }
                pos &+= 1
                skipWS()
                guard pos < count else { return false }
                if base[pos] == 0x7D {
                    pos &+= 1
                } else {
                    guard skipString() else { return false }
                    guard consumeByte(0x3A) else { return false }
                    stack |= (UInt64(1) << depth)
                    depth &+= 1
                    continue
                }
            } else if b == 0x5B { // '['
                guard depth < 64 else { return false }
                pos &+= 1
                skipWS()
                guard pos < count else { return false }
                if base[pos] == 0x5D {
                    pos &+= 1
                } else {
                    stack &= ~(UInt64(1) << depth)
                    depth &+= 1
                    continue
                }
            } else if b == 0x22 { // string
                guard skipString() else { return false }
            } else if b == 0x74 { // true
                guard pos &+ 4 <= count,
                      base[pos &+ 1] == 0x72,
                      base[pos &+ 2] == 0x75,
                      base[pos &+ 3] == 0x65 else { return false }
                pos &+= 4
            } else if b == 0x66 { // false
                guard pos &+ 5 <= count,
                      base[pos &+ 1] == 0x61,
                      base[pos &+ 2] == 0x6C,
                      base[pos &+ 3] == 0x73,
                      base[pos &+ 4] == 0x65 else { return false }
                pos &+= 5
            } else if b == 0x6E { // null
                guard consumeNull() else { return false }
            } else {
                guard skipNumber() else { return false }
            }

            while depth > 0 {
                skipWS()
                guard pos < count else { return false }
                let sep = base[pos]
                let inObject = ((stack >> (depth &- 1)) & 1) == 1
                if sep == 0x2C { // ','
                    pos &+= 1
                    if inObject {
                        skipWS()
                        guard skipString() else { return false }
                        guard consumeByte(0x3A) else { return false }
                    }
                    break
                }
                let expectedClose: UInt8 = inObject ? 0x7D : 0x5D
                guard sep == expectedClose else { return false }
                pos &+= 1
                depth &-= 1
            }
            if depth == 0 {
                return true
            }
        }
    }

    mutating func countAndValidateEntryIDTable() -> Int? {
        guard consumeByte(0x5B) else { return nil }
        skipWS()
        if pos < count && base[pos] == 0x5D {
            pos &+= 1
            return 0
        }
        var rowCount = 0
        while true {
            guard consumeByte(0x5B) else { return nil }
            skipWS()
            if pos < count && base[pos] == 0x5D {
                pos &+= 1
            } else {
                while true {
                    guard let id = parseNonnegativeInt(), id > 0 else { return nil }
                    skipWS()
                    guard pos < count else { return nil }
                    if base[pos] == 0x2C { pos &+= 1; continue }
                    if base[pos] == 0x5D { pos &+= 1; break }
                    return nil
                }
            }
            rowCount &+= 1
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x5D { pos &+= 1; return rowCount }
            return nil
        }
    }

    mutating func countAndValidateNonEmptyStringTable() -> Int? {
        guard consumeByte(0x5B) else { return nil }
        skipWS()
        if pos < count && base[pos] == 0x5D {
            pos &+= 1
            return 0
        }
        var itemCount = 0
        while true {
            guard let r = parseUnescapedStringRange(), !r.isEmpty else { return nil }
            itemCount &+= 1
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x5D { pos &+= 1; return itemCount }
            return nil
        }
    }

    mutating func parseNonEmptyStringTable() -> [String]? {
        guard consumeByte(0x5B) else { return nil }
        var out = [String]()
        skipWS()
        if pos < count && base[pos] == 0x5D {
            pos &+= 1
            return out
        }
        while true {
            guard let r = parseUnescapedStringRange(), !r.isEmpty else { return nil }
            out.append(decodeString(r))
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x5D { pos &+= 1; return out }
            return nil
        }
    }

    mutating func countJSONArrayElements() -> Int? {
        guard consumeByte(0x5B) else { return nil }
        skipWS()
        if pos < count && base[pos] == 0x5D {
            pos &+= 1
            return 0
        }
        var itemCount = 0
        while true {
            guard skipValue() else { return nil }
            itemCount &+= 1
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x5D { pos &+= 1; return itemCount }
            return nil
        }
    }

    struct ValidatedTables {
        var jCount: Int?
        var nCount: Int?
        var sCount: Int?
        var nsCount: Int?
        var pCount: Int?
        var resCount: Int?
        var h: [String]?
        var x: [String]?
        var sid: [String]?
        var pid: [String]?
    }

    mutating func parseTables() -> ValidatedTables? {
        guard consumeByte(0x7B) else { return nil }
        var tables = ValidatedTables()
        var seenF = false
        skipWS()
        if pos < count && base[pos] == 0x7D { return nil }
        while true {
            guard let key = parseUnescapedStringRange(), consumeByte(0x3A) else { return nil }
            let len = key.count
            if len == 1 {
                switch base[key.lowerBound] {
                case 0x6A: // j
                    guard tables.jCount == nil, let c = countAndValidateEntryIDTable() else { return nil }
                    tables.jCount = c
                case 0x6E: // n
                    guard tables.nCount == nil, let c = countAndValidateEntryIDTable() else { return nil }
                    tables.nCount = c
                case 0x73: // s
                    guard tables.sCount == nil, let c = countAndValidateNonEmptyStringTable() else { return nil }
                    tables.sCount = c
                case 0x70: // p
                    guard tables.pCount == nil, let c = countAndValidateNonEmptyStringTable() else { return nil }
                    tables.pCount = c
                case 0x68: // h
                    guard tables.h == nil, let arr = parseNonEmptyStringTable() else { return nil }
                    tables.h = arr
                case 0x78: // x
                    guard tables.x == nil, let arr = parseNonEmptyStringTable() else { return nil }
                    tables.x = arr
                case 0x66: // f
                    guard !seenF else { return nil }
                    seenF = true
                    if !consumeNull() {
                        guard countAndValidateNonEmptyStringTable() != nil else { return nil }
                    }
                default:
                    guard skipValue() else { return nil }
                }
            } else if len == 2, base[key.lowerBound] == 0x6E, base[key.lowerBound &+ 1] == 0x73 { // ns
                guard tables.nsCount == nil, let c = countAndValidateNonEmptyStringTable() else { return nil }
                tables.nsCount = c
            } else if len == 3 {
                if rangeEquals(key, "sid") {
                    guard tables.sid == nil, let arr = parseNonEmptyStringTable() else { return nil }
                    tables.sid = arr
                } else if rangeEquals(key, "pid") {
                    guard tables.pid == nil, let arr = parseNonEmptyStringTable() else { return nil }
                    tables.pid = arr
                } else if rangeEquals(key, "res") {
                    guard tables.resCount == nil, let c = countJSONArrayElements() else { return nil }
                    tables.resCount = c
                } else {
                    guard skipValue() else { return nil }
                }
            } else {
                guard skipValue() else { return nil }
            }
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x7D { pos &+= 1; break }
            return nil
        }
        guard tables.jCount != nil, tables.nCount != nil,
              tables.sCount != nil, tables.nsCount != nil, tables.pCount != nil,
              tables.h != nil, tables.x != nil, tables.sid != nil, tables.pid != nil else {
            return nil
        }
        return tables
    }

    @inline(__always)
    mutating func consumeOptionalBoundedIndex(limit: Int) -> Bool {
        if consumeNull() { return true }
        guard let idx = parseNonnegativeInt(), idx < limit else { return false }
        return true
    }

    mutating func parseSegments(
        tables: ValidatedTables
    ) -> (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)? {
        guard let tableH = tables.h,
              let tableX = tables.x,
              let tableSID = tables.sid,
              let tablePID = tables.pid,
              let jCount = tables.jCount,
              let nCount = tables.nCount,
              let sCount = tables.sCount,
              let nsCount = tables.nsCount,
              let pCount = tables.pCount else {
            return nil
        }
        let hCount = tableH.count
        let xCount = tableX.count
        let sidCount = tableSID.count
        let pidCount = tablePID.count
        let resCount = tables.resCount

        guard consumeByte(0x5B) else { return nil }
        var identifiers = Set<String>(minimumCapacity: hCount)
        var projections = [ReaderSegmentSidecarIdentityProjection]()
        projections.reserveCapacity(hCount)
        skipWS()
        if pos < count && base[pos] == 0x5D {
            pos &+= 1
            return (projections, identifiers)
        }
        while true {
            guard consumeByte(0x5B),
                  let tokenRange = parseUnescapedStringRange(),
                  let identifier = expandedReaderSegmentIdentifier(from: decodeString(tokenRange)),
                  identifiers.insert(identifier).inserted,
                  consumeByte(0x2C),
                  let hIdx = parseNonnegativeInt(), hIdx < hCount,
                  consumeByte(0x2C), consumeOptionalBoundedIndex(limit: jCount),
                  consumeByte(0x2C), consumeOptionalBoundedIndex(limit: nCount),
                  consumeByte(0x2C), consumeOptionalBoundedIndex(limit: sCount),
                  consumeByte(0x2C), consumeOptionalBoundedIndex(limit: nsCount),
                  consumeByte(0x2C), consumeOptionalBoundedIndex(limit: pCount),
                  consumeByte(0x2C) else {
                return nil
            }
            // index 7: jlpt (null or 1...5)
            if !consumeNull() {
                guard let jlpt = parseNonnegativeInt(), jlpt >= 1 && jlpt <= 5 else { return nil }
            }
            guard consumeByte(0x2C),
                  let xIdx = parseNonnegativeInt(), xIdx < xCount,
                  consumeByte(0x2C),
                  let sidIdx = parseNonnegativeInt(), sidIdx < sidCount,
                  consumeByte(0x2C),
                  let pidIdx = parseNonnegativeInt(), pidIdx < pidCount else {
                return nil
            }
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C {
                // index 11: res (optional)
                pos &+= 1
                let resWasNull = consumeNull()
                if !resWasNull {
                    guard let rc = resCount, let resIdx = parseNonnegativeInt(), resIdx < rc else { return nil }
                }
                skipWS()
                guard pos < count else { return nil }
                if base[pos] == 0x2C {
                    // index 12: s12
                    pos &+= 1
                    guard consumeOptionalBoundedIndex(limit: xCount) else { return nil }
                    skipWS()
                    guard pos < count else { return nil }
                    if base[pos] == 0x2C {
                        // index 13: s13
                        pos &+= 1
                        guard consumeOptionalBoundedIndex(limit: xCount) else { return nil }
                        skipWS()
                    }
                } else if resWasNull {
                    // tupleCount == 12 with res == null is invalid per contract
                    return nil
                }
            }
            guard pos < count && base[pos] == 0x5D else { return nil }
            pos &+= 1

            projections.append(ReaderSegmentSidecarIdentityProjection(
                runtimeIdentifier: identifier,
                segmentHash: tableH[hIdx],
                surfaceText: tableX[xIdx],
                sentenceIdentifier: tableSID[sidIdx],
                paragraphIdentifier: tablePID[pidIdx]
            ))
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x5D { pos &+= 1; return (projections, identifiers) }
            return nil
        }
    }

    mutating func parseRoot() -> (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)? {
        guard consumeByte(0x7B) else { return nil }
        var version: Int?
        var tables: ValidatedTables?
        var segmentsStartPos: Int?
        var parsedSegments: (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)?

        skipWS()
        if pos < count && base[pos] == 0x7D { return nil }
        while true {
            guard let key = parseUnescapedStringRange(), consumeByte(0x3A) else { return nil }
            if key.count == 1 {
                switch base[key.lowerBound] {
                case 0x76: // v
                    guard version == nil,
                          let v = parseNonnegativeInt(),
                          v == ReaderCompactSegmentSidecarSchema.currentVersion else { return nil }
                    version = v
                case 0x74: // t
                    guard tables == nil, let t = parseTables() else { return nil }
                    tables = t
                case 0x73: // s
                    guard parsedSegments == nil, segmentsStartPos == nil else { return nil }
                    if let t = tables {
                        guard let segs = parseSegments(tables: t) else { return nil }
                        parsedSegments = segs
                    } else {
                        skipWS()
                        segmentsStartPos = pos
                        guard skipValue() else { return nil }
                    }
                default:
                    guard skipValue() else { return nil }
                }
            } else {
                guard skipValue() else { return nil }
            }
            skipWS()
            guard pos < count else { return nil }
            if base[pos] == 0x2C { pos &+= 1; continue }
            if base[pos] == 0x7D { pos &+= 1; break }
            return nil
        }
        skipWS()
        guard pos == count, version != nil, let tables else { return nil }
        if let parsedSegments {
            return parsedSegments
        }
        if let segmentsStartPos {
            pos = segmentsStartPos
            return parseSegments(tables: tables)
        }
        return nil
    }
}

private func isValidUTF8Bytes(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
    var i = 0
    while i &+ 8 <= count {
        let word = UnsafeRawPointer(base.advanced(by: i)).loadUnaligned(as: UInt64.self)
        if (word & 0x8080_8080_8080_8080) == 0 {
            i &+= 8
            continue
        }
        let b0 = base[i]
        if b0 < 0x80 {
            i &+= 1
        } else if b0 >= 0xC2 && b0 <= 0xDF {
            guard i &+ 1 < count, (base[i &+ 1] & 0xC0) == 0x80 else { return false }
            i &+= 2
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard i &+ 2 < count else { return false }
            let b1 = base[i &+ 1], b2 = base[i &+ 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
            if b0 == 0xE0 && b1 < 0xA0 { return false }
            if b0 == 0xED && b1 >= 0xA0 { return false }
            i &+= 3
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i &+ 3 < count else { return false }
            let b1 = base[i &+ 1], b2 = base[i &+ 2], b3 = base[i &+ 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
            if b0 == 0xF0 && b1 < 0x90 { return false }
            if b0 == 0xF4 && b1 >= 0x90 { return false }
            i &+= 4
        } else {
            return false
        }
    }
    while i < count {
        let b0 = base[i]
        if b0 < 0x80 {
            i &+= 1
        } else if b0 >= 0xC2 && b0 <= 0xDF {
            guard i &+ 1 < count, (base[i &+ 1] & 0xC0) == 0x80 else { return false }
            i &+= 2
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard i &+ 2 < count else { return false }
            let b1 = base[i &+ 1], b2 = base[i &+ 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
            if b0 == 0xE0 && b1 < 0xA0 { return false }
            if b0 == 0xED && b1 >= 0xA0 { return false }
            i &+= 3
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i &+ 3 < count else { return false }
            let b1 = base[i &+ 1], b2 = base[i &+ 2], b3 = base[i &+ 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
            if b0 == 0xF0 && b1 < 0x90 { return false }
            if b0 == 0xF4 && b1 >= 0x90 { return false }
            i &+= 4
        } else {
            return false
        }
    }
    return true
}

/// Fast raw-UTF-8 path for canonical compact segment sidecars.
/// Avoids both `JSONSerialization` ObjC bridging and `JSONDecoder` `Codable`
/// container overhead; returns `nil` on any edge case so callers fall back to
/// `JSONSerialization` as the authoritative oracle.
private func fastPrevalidatedReaderSegmentSidecarIdentityProjections(
    _ sidecar: Data
) -> (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)? {
    sidecar.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress,
              rawBuf.count > 0,
              isValidUTF8Bytes(base, count: rawBuf.count) else {
            return nil
        }
        var validator = FastSidecarIdentityValidator(base: base, count: rawBuf.count)
        return validator.parseRoot()
    }
}

private func prevalidatedReaderSegmentSidecarIdentityProjections(
    _ sidecar: Data
) -> (projections: [ReaderSegmentSidecarIdentityProjection], identifiers: Set<String>)? {
    if let fast = fastPrevalidatedReaderSegmentSidecarIdentityProjections(sidecar) {
        return fast
    }
    guard let object = try? JSONSerialization.jsonObject(with: sidecar),
          let root = object as? [String: Any],
          exactNonnegativeJSONInteger(root["v"])
            == ReaderCompactSegmentSidecarSchema.currentVersion,
          let tables = root["t"] as? [String: Any],
          compactSidecarTablesAreValid(tables),
          let segments = root["s"] as? [[Any]] else {
        return nil
    }

    guard let tableH = tables["h"] as? [Any],
          let tableJ = tables["j"] as? [Any],
          let tableN = tables["n"] as? [Any],
          let tableS = tables["s"] as? [Any],
          let tableNS = tables["ns"] as? [Any],
          let tableP = tables["p"] as? [Any],
          let tableX = tables["x"] as? [Any],
          let tableSID = tables["sid"] as? [Any],
          let tablePID = tables["pid"] as? [Any] else {
        return nil
    }
    let tableRes = tables["res"] as? [Any]

    @inline(__always)
    func tableValue(_ table: [Any], tuple: [Any], index: Int) -> Any? {
        guard tuple.indices.contains(index),
              let tableIndex = exactNonnegativeJSONInteger(tuple[index]),
              table.indices.contains(tableIndex) else {
            return nil
        }
        return table[tableIndex]
    }

    @inline(__always)
    func optionalReferenceIsValid(_ table: [Any], tuple: [Any], index: Int) -> Bool {
        guard tuple.indices.contains(index) else { return false }
        return tuple[index] is NSNull || tableValue(table, tuple: tuple, index: index) != nil
    }

    var identifiers = Set<String>(minimumCapacity: segments.count)
    var projections = [ReaderSegmentSidecarIdentityProjection]()
    projections.reserveCapacity(segments.count)
    for tuple in segments {
        guard (11...14).contains(tuple.count),
              let token = tuple.first as? String,
              let identifier = expandedReaderSegmentIdentifier(from: token),
              identifiers.insert(identifier).inserted,
              let segmentHash = tableValue(tableH, tuple: tuple, index: 1) as? String,
              !segmentHash.isEmpty,
              optionalReferenceIsValid(tableJ, tuple: tuple, index: 2),
              optionalReferenceIsValid(tableN, tuple: tuple, index: 3),
              optionalReferenceIsValid(tableS, tuple: tuple, index: 4),
              optionalReferenceIsValid(tableNS, tuple: tuple, index: 5),
              optionalReferenceIsValid(tableP, tuple: tuple, index: 6),
              optionalJLPTLevelIsValid(tuple[7]),
              let surface = tableValue(tableX, tuple: tuple, index: 8) as? String,
              !surface.isEmpty,
              let sentence = tableValue(tableSID, tuple: tuple, index: 9) as? String,
              !sentence.isEmpty,
              let paragraph = tableValue(tablePID, tuple: tuple, index: 10) as? String,
              !paragraph.isEmpty,
              (tuple.count == 11
                || (tableRes != nil && tableValue(tableRes!, tuple: tuple, index: 11) != nil)
                || (tuple.count >= 13 && tuple[11] is NSNull)),
              (tuple.count < 13
                || tuple[12] is NSNull
                || (tableValue(tableX, tuple: tuple, index: 12) as? String)?.isEmpty == false),
              (tuple.count < 14
                || tuple[13] is NSNull
                || (tableValue(tableX, tuple: tuple, index: 13) as? String)?.isEmpty == false) else {
            return nil
        }
        projections.append(ReaderSegmentSidecarIdentityProjection(
            runtimeIdentifier: identifier,
            segmentHash: segmentHash,
            surfaceText: surface,
            sentenceIdentifier: sentence,
            paragraphIdentifier: paragraph
        ))
    }
    return (projections, identifiers)
}

private func validatedReaderSegmentSidecarIdentityProjections(
    _ sidecar: Data,
    generatedSegmentIdentifiers: [String]
) -> [ReaderSegmentSidecarIdentityProjection]? {
    guard let prevalidated = prevalidatedReaderSegmentSidecarIdentityProjections(sidecar),
          prevalidated.projections.count == generatedSegmentIdentifiers.count else {
        return nil
    }
    let documentIdentifierSet = Set(generatedSegmentIdentifiers)
    guard documentIdentifierSet.count == generatedSegmentIdentifiers.count,
          prevalidated.identifiers == documentIdentifierSet,
          prevalidated.projections.map(\.runtimeIdentifier) == generatedSegmentIdentifiers else {
        return nil
    }
    return prevalidated.projections
}

private let maximumExactJSONInteger = 9_007_199_254_740_991

private func exactNonnegativeJSONInteger(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else {
        return nil
    }
    let doubleValue = number.doubleValue
    guard doubleValue.isFinite,
          doubleValue >= 0,
          doubleValue.rounded(.towardZero) == doubleValue,
          doubleValue <= Double(maximumExactJSONInteger),
          doubleValue < Double(Int.max) else {
        return nil
    }
    return Int(doubleValue)
}

private func exactPositiveJSONInteger(_ value: Any?) -> Int? {
    guard let integer = exactNonnegativeJSONInteger(value), integer > 0 else { return nil }
    return integer
}

private func optionalJLPTLevelIsValid(_ value: Any) -> Bool {
    if value is NSNull { return true }
    guard let level = exactNonnegativeJSONInteger(value) else { return false }
    return (1...5).contains(level)
}

private func compactSidecarTablesAreValid(_ tables: [String: Any]) -> Bool {
    func entryIDTableIsValid(_ key: String) -> Bool {
        guard let rows = tables[key] as? [Any] else { return false }
        return rows.allSatisfy { row in
            guard let identifiers = row as? [Any] else { return false }
            return identifiers.allSatisfy { exactPositiveJSONInteger($0) != nil }
        }
    }
    func stringTableIsValid(_ key: String) -> Bool {
        guard let values = tables[key] as? [Any] else { return false }
        return values.allSatisfy { ($0 as? String)?.isEmpty == false }
    }
    guard entryIDTableIsValid("j"), entryIDTableIsValid("n"),
          stringTableIsValid("s"), stringTableIsValid("ns"),
          stringTableIsValid("p"), stringTableIsValid("h"),
          stringTableIsValid("x"), stringTableIsValid("sid"),
          stringTableIsValid("pid") else {
        return false
    }
    if let resolutions = tables["res"], !(resolutions is [Any]) { return false }
    if let fingerprints = tables["f"] {
        guard fingerprints is NSNull || stringTableIsValid("f") else { return false }
    }
    return true
}

private func expandedReaderSegmentIdentifier(from token: String) -> String? {
    guard let first = token.first else { return nil }
    if first == "!" {
        let identifier = String(token.dropFirst())
        return identifier.isEmpty ? nil : identifier
    }
    if first == "~" {
        let suffix = String(token.dropFirst())
        return suffix.isEmpty ? nil : "_m" + suffix
    }
    // The producer strips only the common `mnb-s` prefix. Its suffix may
    // contain separators such as the hyphens used by body/chunk identifiers.
    return "mnb-s" + token
}

struct ReaderExternalSegmentSidecarEntry: Sendable {
    let data: Data
    let signature: String
}

final class ReaderExternalSegmentSidecarStore: @unchecked Sendable {
    static let shared = ReaderExternalSegmentSidecarStore()

    private static let lowercaseHexDigits = Array("0123456789abcdef".utf8)
    private static let lowNibbleMask: UInt8 = 0x0F

    private let lock = NSLock()
    private let diskLock = NSLock()
    private let totalByteLimit: Int
    private let countLimit: Int
    private let diskByteLimit: Int
    private let diskCountLimit: Int
    private let maximumDiskAge: TimeInterval
    private let directoryURL: URL
    private var entries = [String: ReaderExternalSegmentSidecarEntry]()
    private var durableTokens = Set<String>()
    private var tokensInAccessOrder = [String]()
    private var totalBytes = 0

    init(
        directoryURL: URL = ReaderExternalSegmentSidecarStore.defaultDirectoryURL,
        totalByteLimit: Int = 24 * 1024 * 1024,
        countLimit: Int = 32,
        diskByteLimit: Int = 256 * 1024 * 1024,
        diskCountLimit: Int = 1_024,
        maximumDiskAge: TimeInterval = 90 * 24 * 60 * 60,
        now: Date = Date()
    ) {
        self.directoryURL = directoryURL
        self.totalByteLimit = max(totalByteLimit, 1)
        self.countLimit = max(countLimit, 1)
        self.diskByteLimit = max(diskByteLimit, 1)
        self.diskCountLimit = max(diskCountLimit, 1)
        self.maximumDiskAge = max(maximumDiskAge, 0)
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        var resourceURL = directoryURL
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(resourceValues)
        _ = pruneDiskCache(now: now)
    }

    func insert(_ data: Data) -> (token: String, signature: String)? {
        let token = Self.contentToken(for: data)
        let signature = "sha256:\(data.count):\(token)"
        let entry = ReaderExternalSegmentSidecarEntry(data: data, signature: signature)
        // An entry larger than both tiers could never be served while honoring
        // either configured byte budget. Do not publish a dangling URL for it.
        guard data.count <= totalByteLimit || data.count <= diskByteLimit else {
            return nil
        }
        let isDurable = data.count <= diskByteLimit
            && persistIfNeeded(data, token: token)

        lock.lock()
        insertIntoMemory(entry, token: token, isDurable: isDurable)
        let isMemoryResident = entries[token] != nil
        lock.unlock()
        guard isDurable || isMemoryResident else { return nil }
        return (token, signature)
    }

    func entry(for token: String) -> ReaderExternalSegmentSidecarEntry? {
        guard Self.isValidToken(token) else { return nil }
        lock.lock()
        if let entry = entries[token] {
            touch(token)
            lock.unlock()
            return entry
        }
        lock.unlock()

        let fileURL = directoryURL.appendingPathComponent(token, isDirectory: false)
        diskLock.lock()
        let diskData = try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
        let dataIsValid = diskData.map { Self.contentToken(for: $0) == token }
            ?? false
        if dataIsValid {
            touchDiskFile(fileURL)
        }
        diskLock.unlock()
        guard let data = diskData, dataIsValid else {
            return nil
        }
        let entry = ReaderExternalSegmentSidecarEntry(
            data: data,
            signature: "sha256:\(data.count):\(token)"
        )
        lock.lock()
        insertIntoMemory(entry, token: token, isDurable: true)
        lock.unlock()
        return entry
    }

    private func persistIfNeeded(_ data: Data, token: String) -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        let fileURL = directoryURL.appendingPathComponent(token, isDirectory: false)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let storedData = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
               Self.contentToken(for: storedData) == token {
                touchDiskFile(fileURL)
                return true
            }
        }
        do {
            try data.write(to: fileURL, options: [.atomic])
            // Enforce the disk budget during long-lived reader sessions, not
            // only the next time this process constructs the store.
            guard pruneDiskCache(now: Date(), preserving: token) else {
                // If older files cannot be removed, keep the configured disk
                // bound authoritative and fall back to the bounded memory tier.
                try? FileManager.default.removeItem(at: fileURL)
                return false
            }
            return FileManager.default.fileExists(atPath: fileURL.path)
        } catch {
            return false
        }
    }

    private func insertIntoMemory(
        _ entry: ReaderExternalSegmentSidecarEntry,
        token: String,
        isDurable: Bool
    ) {
        if let previous = entries.updateValue(entry, forKey: token) {
            totalBytes -= previous.data.count
        }
        if isDurable {
            durableTokens.insert(token)
        } else {
            durableTokens.remove(token)
        }
        touch(token)
        totalBytes += entry.data.count
        evictEntriesIfNeeded()
    }

    private func touch(_ token: String) {
        tokensInAccessOrder.removeAll { $0 == token }
        tokensInAccessOrder.append(token)
    }

    private func evictEntriesIfNeeded() {
        while entries.count > countLimit || totalBytes > totalByteLimit {
            // Prefer evicting entries that can be reloaded from disk. If disk
            // persistence failed, still evict the oldest in-memory entry so a
            // disk-full or permission failure cannot disable the memory bound.
            guard let index = tokensInAccessOrder.firstIndex(
                where: durableTokens.contains
            ) ?? tokensInAccessOrder.indices.first else { break }
            let token = tokensInAccessOrder.remove(at: index)
            durableTokens.remove(token)
            if let removed = entries.removeValue(forKey: token) {
                totalBytes -= removed.data.count
            }
        }
    }

    @discardableResult
    private func pruneDiskCache(
        now: Date,
        preserving preservedToken: String? = nil
    ) -> Bool {
        struct DiskEntry {
            let url: URL
            let byteCount: Int
            let lastUsedAt: Date
        }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        var entries = urls.compactMap { url -> DiskEntry? in
            guard Self.isValidToken(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return nil
            }
            return DiskEntry(
                url: url,
                byteCount: max(values.fileSize ?? 0, 0),
                lastUsedAt: values.contentModificationDate ?? .distantPast
            )
        }
        entries.sort {
            if $0.lastUsedAt != $1.lastUsedAt {
                return $0.lastUsedAt < $1.lastUsedAt
            }
            return $0.url.lastPathComponent < $1.url.lastPathComponent
        }

        var totalDiskBytes = entries.reduce(into: 0) { total, entry in
            let (sum, overflow) = total.addingReportingOverflow(entry.byteCount)
            total = overflow ? Int.max : sum
        }
        var remainingCount = entries.count
        let oldestAllowedDate = now.addingTimeInterval(-maximumDiskAge)
        for entry in entries {
            guard entry.url.lastPathComponent != preservedToken else { continue }
            let isExpired = entry.lastUsedAt < oldestAllowedDate
            let isOverBudget = remainingCount > diskCountLimit || totalDiskBytes > diskByteLimit
            guard isExpired || isOverBudget else { continue }
            guard (try? FileManager.default.removeItem(at: entry.url)) != nil else { continue }
            remainingCount -= 1
            totalDiskBytes = max(totalDiskBytes - entry.byteCount, 0)
        }
        return remainingCount <= diskCountLimit && totalDiskBytes <= diskByteLimit
    }

    func memoryUsageForTesting() -> (byteCount: Int, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (totalBytes, entries.count)
    }

    func diskUsageForTesting() -> (byteCount: Int, count: Int) {
        diskLock.lock()
        defer { diskLock.unlock() }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.reduce(into: (byteCount: 0, count: 0)) { usage, url in
            guard Self.isValidToken(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return }
            usage.byteCount += max(values.fileSize ?? 0, 0)
            usage.count += 1
        }
    }

    private func touchDiskFile(_ fileURL: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileURL.path
        )
    }

    private static func contentToken(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var tokenBytes = [UInt8]()
        tokenBytes.reserveCapacity(SHA256.Digest.byteCount * 2)
        for byte in digest {
            tokenBytes.append(lowercaseHexDigits[Int(byte >> 4)])
            tokenBytes.append(lowercaseHexDigits[Int(byte & lowNibbleMask)])
        }
        return String(decoding: tokenBytes, as: UTF8.self)
    }

    fileprivate static func isValidToken(_ token: String) -> Bool {
        token.utf8.count == SHA256.Digest.byteCount * 2
            && token.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
            }
    }

    private static var defaultDirectoryURL: URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("ManabiReaderSegmentSidecars-v1", isDirectory: true)
    }
}

enum ReaderExternalSegmentSidecarScheme: String, Sendable {
    case ebook
    case internalReader = "internal"

    fileprivate func endpointURL(token: String) -> String {
        switch self {
        case .ebook:
            return "ebook://ebook/processed-section-sidecar/\(token)"
        case .internalReader:
            return "internal://local/reader-sidecar/\(token)"
        }
    }

    var endpointPathPrefix: String {
        switch self {
        case .ebook: "/processed-section-sidecar/"
        case .internalReader: "/reader-sidecar/"
        }
    }

    private var endpointHost: String {
        switch self {
        case .ebook: "ebook"
        case .internalReader: "local"
        }
    }

    func token(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == rawValue,
              components.host?.lowercased() == endpointHost,
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil,
              components.percentEncodedPath.hasPrefix(endpointPathPrefix) else {
            return nil
        }
        let token = String(components.percentEncodedPath.dropFirst(endpointPathPrefix.count))
        return ReaderExternalSegmentSidecarStore.isValidToken(token) ? token : nil
    }
}

func readerExternalSegmentSidecarResponse(
    for url: URL,
    scheme: ReaderExternalSegmentSidecarScheme,
    store: ReaderExternalSegmentSidecarStore = .shared
) -> (response: HTTPURLResponse, data: Data)? {
    guard let token = scheme.token(from: url),
          let entry = store.entry(for: token) else {
        return nil
    }
    let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: [
            "Content-Type": "application/json; charset=utf-8",
            "Content-Length": "\(entry.data.count)",
            "Cache-Control": "no-store",
            "X-Manabi-Sidecar-Signature": entry.signature,
        ]
    )!
    return (response, entry.data)
}

struct ReaderExternalizedSegmentSidecarHTML: Sendable {
    let documentHTML: Data
    let canonicalSidecarByteCount: Int
    let signature: String?
    let endpointURL: String?
}

struct ReaderPublishedSegmentSidecar: Sendable {
    let documentHTML: Data
    let headDescriptor: Data?
    let canonicalSidecarByteCount: Int
    let signature: String?
    let endpointURL: String?
}

// Version 5 stores processing authority explicitly and rejects older envelopes
// whose authority was reconstructed through a permissive initializer default.
private let readerProcessedSegmentSidecarEnvelopePrefix = Array("MNBPSC5".utf8)
private let readerProcessedSegmentSidecarEnvelopeLengthByteCount = MemoryLayout<UInt64>.size
private let readerProcessedSegmentSidecarEnvelopeAuthorityByteCount = 1

func splitCanonicalReaderSegmentSidecar(
    from htmlBytes: [UInt8]
) -> EbookProcessedSectionPayload? {
    guard let ranges = canonicalReaderSegmentSidecarRanges(in: htmlBytes) else { return nil }
    let canonicalData = Data(htmlBytes[ranges.content])
    guard !canonicalData.isEmpty else { return nil }
    var documentHTML = Data()
    documentHTML.reserveCapacity(htmlBytes.count - ranges.element.count)
    documentHTML.append(contentsOf: htmlBytes[..<ranges.element.lowerBound])
    documentHTML.append(contentsOf: htmlBytes[ranges.element.upperBound...])
    return EbookProcessedSectionPayload(
        documentHTML: documentHTML,
        segmentSidecar: canonicalData
    )
}

func splitCanonicalReaderSegmentSidecar(
    from htmlBytes: [UInt8],
    completionProof: EbookReaderProcessingCompletionProof
) -> EbookProcessedSectionPayload? {
    guard let split = splitCanonicalReaderSegmentSidecar(from: htmlBytes) else {
        return nil
    }
    return completionProof.complete(
        documentHTML: split.documentHTML,
        segmentSidecar: split.segmentSidecar
    )
}

public func encodedEbookProcessedSectionCacheValue(
    _ payload: EbookProcessedSectionPayload
) -> [UInt8] {
    var bytes = readerProcessedSegmentSidecarEnvelopePrefix
    bytes.reserveCapacity(
        readerProcessedSegmentSidecarEnvelopePrefix.count
            + (readerProcessedSegmentSidecarEnvelopeLengthByteCount * 2)
            + readerProcessedSegmentSidecarEnvelopeAuthorityByteCount
            + payload.combinedByteCount
    )
    appendLittleEndianUInt64(UInt64(payload.documentHTML.count), to: &bytes)
    appendLittleEndianUInt64(UInt64(payload.segmentSidecar.count), to: &bytes)
    bytes.append(payload.isAuthoritativelyProcessed ? 1 : 0)
    bytes.append(contentsOf: payload.documentHTML)
    bytes.append(contentsOf: payload.segmentSidecar)
    return bytes
}

public func decodedEbookProcessedSectionCacheRawParts(
    _ bytes: [UInt8]
) -> (documentHTML: Data, segmentSidecar: Data, isAuthoritative: Bool)? {
    decodedEbookProcessedSectionCacheRawParts(bytes[...])
}

public func decodedEbookProcessedSectionCacheRawParts(
    _ bytes: ArraySlice<UInt8>
) -> (documentHTML: Data, segmentSidecar: Data, isAuthoritative: Bool)? {
    let headerByteCount = readerProcessedSegmentSidecarEnvelopePrefix.count
        + (readerProcessedSegmentSidecarEnvelopeLengthByteCount * 2)
        + readerProcessedSegmentSidecarEnvelopeAuthorityByteCount
    guard bytes.count >= headerByteCount,
          bytes.starts(with: readerProcessedSegmentSidecarEnvelopePrefix) else {
        return nil
    }
    var cursor = bytes.startIndex + readerProcessedSegmentSidecarEnvelopePrefix.count
    guard let documentLength = readLittleEndianUInt64(from: bytes, cursor: &cursor),
          let sidecarLength = readLittleEndianUInt64(from: bytes, cursor: &cursor),
          documentLength <= UInt64(Int.max),
          sidecarLength <= UInt64(Int.max) else {
        return nil
    }
    guard cursor < bytes.endIndex else { return nil }
    let authorityByte = bytes[cursor]
    guard authorityByte == 0 || authorityByte == 1 else { return nil }
    cursor += readerProcessedSegmentSidecarEnvelopeAuthorityByteCount
    let remainingByteCount = bytes.endIndex - cursor
    let documentByteCount = Int(documentLength)
    let sidecarByteCount = Int(sidecarLength)
    guard documentByteCount <= remainingByteCount,
          sidecarByteCount == remainingByteCount - documentByteCount else {
        return nil
    }
    let documentEnd = cursor + documentByteCount
    let documentHTML = Data(bytes[cursor..<documentEnd])
    let segmentSidecar = Data(bytes[documentEnd...])
    return (documentHTML: documentHTML, segmentSidecar: segmentSidecar, isAuthoritative: authorityByte == 1)
}

public func decodedEbookProcessedSectionCacheValue(
    _ bytes: [UInt8]
) -> EbookProcessedSectionPayload? {
    decodedEbookProcessedSectionCacheValue(bytes[...])
}

public func decodedEbookProcessedSectionCacheValue(
    _ bytes: ArraySlice<UInt8>
) -> EbookProcessedSectionPayload? {
    guard let parts = decodedEbookProcessedSectionCacheRawParts(bytes) else {
        return nil
    }
    if parts.isAuthoritative {
        return EbookProcessedSectionPayload.revalidatedCachedReaderProcessing(
            documentHTML: parts.documentHTML,
            segmentSidecar: parts.segmentSidecar
        )
    }
    return EbookProcessedSectionPayload(
        documentHTML: parts.documentHTML,
        segmentSidecar: parts.segmentSidecar
    )
}

func externalizingCanonicalReaderSegmentSidecar(
    in htmlBytes: [UInt8],
    scheme: ReaderExternalSegmentSidecarScheme,
    store: ReaderExternalSegmentSidecarStore = .shared
) -> ReaderExternalizedSegmentSidecarHTML {
    var inline: ReaderExternalizedSegmentSidecarHTML {
        ReaderExternalizedSegmentSidecarHTML(
            documentHTML: Data(htmlBytes),
            canonicalSidecarByteCount: 0,
            signature: nil,
            endpointURL: nil
        )
    }
    // Fast single-pass UTF-8 externalization avoids a full SwiftSoup.parse of
    // the already-processed HTML + inline JSON sidecar on clean documents.
    // On any ambiguity or mismatch, fall through to the SwiftSoup oracle below.
    let payload: EbookProcessedSectionPayload
    if let split = splitCanonicalReaderSegmentSidecar(from: htmlBytes) {
        let fastPayload: EbookProcessedSectionPayload? = {
            let sidecarGroup: DispatchGroup?
            let sidecarBox: PrevalidatedSidecarBox?
            if !split.segmentSidecar.isEmpty && split.documentHTML.count >= 4096 {
                let group = DispatchGroup()
                let box = PrevalidatedSidecarBox()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    box.revisionHex = String(fastStableHash(data: split.segmentSidecar), radix: 16, uppercase: true)
                    box.result = prevalidatedReaderSegmentSidecarIdentityProjections(split.segmentSidecar)
                    group.leave()
                }
                sidecarGroup = group
                sidecarBox = box
            } else {
                sidecarGroup = nil
                sidecarBox = nil
            }
            defer { sidecarGroup?.wait() }
            guard let fast = fastInspectProcessedDocumentHTML(
                split.documentHTML,
                includeSourceVisibleTextDigest: false
            ),
            let markedDocumentHTML = readerDocumentHTMLByInstallingOwnershipMarker(
                fast: fast,
                documentHTML: split.documentHTML,
                segmentSidecar: split.segmentSidecar,
                expectedSourceVisibleTextDigest: nil,
                sidecarGroup: sidecarGroup,
                sidecarBox: sidecarBox
            ) else {
                return nil
            }
            return EbookProcessedSectionPayload(
                validatedDocumentHTML: markedDocumentHTML,
                segmentSidecar: split.segmentSidecar
            )
        }()
        if let fastPayload {
            payload = fastPayload
        } else if let sourceHTML = String(bytes: htmlBytes, encoding: .utf8),
                  let sourceDocument = try? SwiftSoup.parse(sourceHTML),
                  let completionProof = EbookReaderProcessingCompletionProof(
                    sourceDocument: sourceDocument
                  ) {
            payload = completionProof.complete(
                documentHTML: split.documentHTML,
                segmentSidecar: split.segmentSidecar
            )
        } else {
            return inline
        }
    } else {
        return inline
    }
    guard let insertionIndex = readerExternalSidecarDescriptorInsertionIndex(in: payload.documentHTML) else {
        return inline
    }
    let published = publishingCanonicalReaderSegmentSidecar(
        payload,
        scheme: scheme,
        store: store
    )
    guard let descriptor = published.headDescriptor else {
        // Splitting removes the canonical inline sidecar before publication.
        // If authority validation or storage rejects the external payload,
        // retain the original document so lookup/tracking metadata is not
        // silently discarded from an otherwise usable reader render.
        return inline
    }
    var output = Data()
    output.reserveCapacity(published.documentHTML.count + descriptor.count)
    output.append(published.documentHTML[..<insertionIndex])
    output.append(descriptor)
    output.append(published.documentHTML[insertionIndex...])
    return ReaderExternalizedSegmentSidecarHTML(
        documentHTML: output,
        canonicalSidecarByteCount: published.canonicalSidecarByteCount,
        signature: published.signature,
        endpointURL: published.endpointURL
    )
}

private func readerExternalSidecarDescriptorInsertionIndex(in html: Data) -> Data.Index? {
    let rawTextTags: [(opening: StaticString, closing: StaticString)] = [
        ("<style", "</style"), ("<title", "</title"), ("<script", "</script"),
        ("<textarea", "</textarea"), ("<iframe", "</iframe"), ("<xmp", "</xmp"),
        ("<noembed", "</noembed"), ("<noframes", "</noframes"),
    ]
    return html.withUnsafeBytes { buffer -> Data.Index? in
        guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let count = buffer.count
        func matchesTag(_ name: StaticString, at index: Int) -> Bool {
            let end = index + name.utf8CodeUnitCount
            return end < count && htmlIsTagNameBoundary(base[end])
                && UTF8MarkupScanner.bytesMatchLowercased(
                    base, at: index, count: name.utf8CodeUnitCount, expected: name
                )
        }

        var index = 0
        if count >= 3, base[0] == 0xEF, base[1] == 0xBB, base[2] == 0xBF {
            index = 3
        }
        var firstContentIndex: Int?
        var rawTextTag: (opening: StaticString, closing: StaticString)?
        while index < count {
            guard base[index] == ReaderHTMLASCII.lessThan else {
                if firstContentIndex == nil && !UTF8MarkupScanner.isHTMLWhitespace(base[index]) {
                    firstContentIndex = index
                }
                index += 1
                continue
            }
            if let raw = rawTextTag {
                if matchesTag(raw.closing, at: index) {
                    guard let end = UTF8MarkupScanner.scanTagEnd(in: base, count: count, from: index + 2) else {
                        return nil
                    }
                    rawTextTag = nil
                    index = end + 1
                } else {
                    // Legacy script comments can change how the next closing tag is interpreted.
                    if raw.opening.withUTF8Buffer({ $0.elementsEqual("<script".utf8) }),
                       htmlASCIIMatches(
                            ReaderHTMLASCII.commentOpening, in: html, at: html.startIndex + index,
                            caseInsensitive: false
                       ) {
                        return nil
                    }
                    index += 1
                }
                continue
            }

            switch UTF8MarkupScanner.skipXMLComment(in: base, count: count, from: index) {
            case .skipped(let nextIndex):
                index = nextIndex
                continue
            case .unterminated:
                return nil
            case .notPresent:
                break
            }
            switch UTF8MarkupScanner.skipProcessingInstruction(in: base, count: count, from: index) {
            case .skipped(let nextIndex):
                index = nextIndex
                continue
            case .unterminated:
                return nil
            case .notPresent:
                break
            }

            let next = index + 1
            if next < count, base[next] == ReaderHTMLASCII.exclamationMark {
                guard matchesTag("<!doctype", at: index),
                      let end = UTF8MarkupScanner.scanTagEnd(in: base, count: count, from: index + 9) else {
                    return nil
                }
                index = end + 1
                continue
            }

            if firstContentIndex == nil { firstContentIndex = index }
            let nameStart = next < count && base[next] == ReaderHTMLASCII.forwardSlash ? next + 1 : next
            guard nameStart < count, ReaderHTMLASCII.lowercaseLetters.contains(
                UTF8MarkupScanner.lowerASCII(base[nameStart])
            ) else {
                index += 1
                continue
            }
            guard let end = UTF8MarkupScanner.scanTagEnd(in: base, count: count, from: nameStart) else {
                return nil
            }
            if matchesTag("</head", at: index) || matchesTag("<body", at: index) {
                return html.startIndex + index
            }
            // The insertion scanner cannot resolve nested template markup or scripting modes.
            if matchesTag("<template", at: index) || matchesTag("<noscript", at: index)
                || matchesTag("<plaintext", at: index) {
                return nil
            }
            rawTextTag = rawTextTags.first { matchesTag($0.opening, at: index) }
            index = end + 1
        }
        guard rawTextTag == nil, let firstContentIndex else { return nil }
        return html.startIndex + firstContentIndex
    }
}

private func readerDocumentPreambleEndIndex(in html: Data) -> Data.Index {
    let bytes = Array(html)
    // Preserve leading XML declarations, comments, and DOCTYPE so prepending <meta> never forces quirks mode.
    var cursor = 0
    while cursor < bytes.count {
        while cursor < bytes.count && (bytes[cursor] == 0x20 || bytes[cursor] == 0x09 || bytes[cursor] == 0x0A || bytes[cursor] == 0x0D) {
            cursor += 1
        }
        if cursor + 4 <= bytes.count,
           bytes[cursor] == 0x3C, bytes[cursor + 1] == 0x21,
           bytes[cursor + 2] == 0x2D, bytes[cursor + 3] == 0x2D {
            var closeCursor = cursor + 4
            var foundClose = false
            while closeCursor + 2 < bytes.count {
                if bytes[closeCursor] == 0x2D, bytes[closeCursor + 1] == 0x2D, bytes[closeCursor + 2] == 0x3E {
                    cursor = closeCursor + 3
                    foundClose = true
                    break
                }
                closeCursor += 1
            }
            if foundClose { continue }
            break
        }
        if cursor + 2 <= bytes.count, bytes[cursor] == 0x3C, (bytes[cursor + 1] == 0x3F || bytes[cursor + 1] == 0x21) {
            if let closeOffset = bytes[cursor...].firstIndex(of: 0x3E) {
                cursor = closeOffset + 1
                continue
            }
        }
        break
    }
    return html.index(html.startIndex, offsetBy: cursor)
}

private func findASCIIInsensitiveTag(
    _ lowercaseNeedle: [UInt8],
    requireTagBoundary: Bool,
    in haystack: [UInt8]
) -> Int? {
    let n = lowercaseNeedle.count
    guard n > 0, haystack.count >= n else { return nil }
    let limit = haystack.count - n
    outer: for i in 0...limit {
        for j in 0..<n {
            var b = haystack[i + j]
            if b >= 0x41 && b <= 0x5A { b += 32 }
            if b != lowercaseNeedle[j] {
                continue outer
            }
        }
        if requireTagBoundary {
            let after = i + n
            guard after < haystack.count else { continue outer }
            let next = haystack[after]
            guard next == 0x3E || next == 0x2F || next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D else {
                continue outer
            }
        }
        return i
    }
    return nil
}

func publishingCanonicalReaderSegmentSidecar(
    _ payload: EbookProcessedSectionPayload,
    scheme: ReaderExternalSegmentSidecarScheme,
    store: ReaderExternalSegmentSidecarStore = .shared
) -> ReaderPublishedSegmentSidecar {
    guard !payload.segmentSidecar.isEmpty,
          ebookProcessedSectionPayloadHasDurableSegmentIdentities(payload) else {
        return ReaderPublishedSegmentSidecar(
            documentHTML: payload.documentHTML,
            headDescriptor: nil,
            canonicalSidecarByteCount: 0,
            signature: nil,
            endpointURL: nil
        )
    }
    guard let stored = store.insert(payload.segmentSidecar) else {
        return ReaderPublishedSegmentSidecar(
            documentHTML: payload.documentHTML,
            headDescriptor: nil,
            canonicalSidecarByteCount: 0,
            signature: nil,
            endpointURL: nil
        )
    }
    let endpointURL = scheme.endpointURL(token: stored.token)
    let descriptor = Data(
        "<meta name=\"mnb-segment-sidecar\" content=\"\(endpointURL)\" data-mnb-segment-sidecar-signature=\"\(stored.signature)\">".utf8
    )
    return ReaderPublishedSegmentSidecar(
        documentHTML: payload.documentHTML,
        headDescriptor: descriptor,
        canonicalSidecarByteCount: payload.segmentSidecar.count,
        signature: stored.signature,
        endpointURL: endpointURL
    )
}

private func canonicalReaderSegmentSidecarRanges(
    in htmlBytes: [UInt8]
) -> (element: Range<Int>, content: Range<Int>)? {
    let ranges = canonicalReaderSegmentSidecarRangeList(in: Data(htmlBytes))
    return ranges.count == 1 ? ranges[0] : nil
}

private func canonicalReaderSegmentSidecarRangeList(
    in htmlData: Data
) -> [(element: Range<Int>, content: Range<Int>)] {
    var ranges = [(element: Range<Int>, content: Range<Int>)]()
    var searchStart = htmlData.startIndex

    while searchStart < htmlData.endIndex,
          let tagStart = htmlData[searchStart...].firstIndex(of: ReaderHTMLASCII.lessThan) {
        if htmlASCIIMatches(
            ReaderHTMLASCII.commentOpening,
            in: htmlData,
            at: tagStart,
            caseInsensitive: false
        ) {
            guard let commentEnd = htmlASCIIRange(
                of: ReaderHTMLASCII.commentClosing,
                in: htmlData,
                startingAt: tagStart + ReaderHTMLASCII.commentOpening.count,
                caseInsensitive: false
            ) else {
                return []
            }
            searchStart = commentEnd.upperBound
            continue
        }
        guard htmlIsScriptTag(in: htmlData, at: tagStart, isClosing: false) else {
            if htmlMayStartTag(in: htmlData, at: tagStart),
               let tagEnd = htmlTagEnd(in: htmlData, startingAt: tagStart) {
                searchStart = tagEnd
            } else {
                searchStart = tagStart + 1
            }
            continue
        }
        guard let openingTagEnd = htmlTagEnd(in: htmlData, startingAt: tagStart),
              let closingTagStart = htmlClosingScriptTagStart(
                in: htmlData,
                startingAt: openingTagEnd
              ),
              let closingTagEnd = htmlTagEnd(in: htmlData, startingAt: closingTagStart) else {
            return []
        }
        let openingTagHTML = String(
            decoding: htmlData[tagStart..<openingTagEnd],
            as: UTF8.self
        )
        if let fragment = try? SwiftSoup.parseBodyFragment(openingTagHTML + "</script>"),
           let script = try? fragment.getElementsByTag("script").first(),
           script.id() == "mnb-segment-metadata" {
            ranges.append((
                tagStart..<closingTagEnd,
                openingTagEnd..<closingTagStart
            ))
        }
        searchStart = closingTagEnd
    }
    return ranges
}

private enum ReaderHTMLASCII {
    static let lessThan = UInt8(ascii: "<")
    static let greaterThan = UInt8(ascii: ">")
    static let forwardSlash = UInt8(ascii: "/")
    static let singleQuote = UInt8(ascii: "'")
    static let doubleQuote = UInt8(ascii: "\"")
    static let space = UInt8(ascii: " ")
    static let horizontalTab = UInt8(ascii: "\t")
    static let lineFeed = UInt8(ascii: "\n")
    static let carriageReturn = UInt8(ascii: "\r")
    static let formFeed = UInt8(ascii: "\u{000C}")
    static let uppercaseLetters = UInt8(ascii: "A")...UInt8(ascii: "Z")
    static let lowercaseLetters = UInt8(ascii: "a")...UInt8(ascii: "z")
    static let lowercaseOffset = UInt8(ascii: "a") - UInt8(ascii: "A")
    static let exclamationMark = UInt8(ascii: "!")
    static let questionMark = UInt8(ascii: "?")
    static let scriptTagName = Array("script".utf8)
    static let commentOpening = Array("<!--".utf8)
    static let commentClosing = Array("-->".utf8)
}

private func htmlASCIILowercased(_ byte: UInt8) -> UInt8 {
    ReaderHTMLASCII.uppercaseLetters.contains(byte)
        ? byte + ReaderHTMLASCII.lowercaseOffset
        : byte
}

private func htmlASCIIMatches(
    _ pattern: [UInt8],
    in data: Data,
    at start: Int,
    caseInsensitive: Bool = true
) -> Bool {
    guard start >= data.startIndex,
          pattern.count <= data.endIndex - start else {
        return false
    }
    for offset in pattern.indices {
        let sourceByte = data[start + offset]
        let patternByte = pattern[offset]
        if caseInsensitive {
            guard htmlASCIILowercased(sourceByte) == htmlASCIILowercased(patternByte) else {
                return false
            }
        } else if sourceByte != patternByte {
            return false
        }
    }
    return true
}

private func htmlASCIIRange(
    of pattern: [UInt8],
    in data: Data,
    startingAt start: Int,
    caseInsensitive: Bool = true
) -> Range<Int>? {
    guard !pattern.isEmpty,
          start >= data.startIndex,
          pattern.count <= data.endIndex - start else {
        return nil
    }
    let finalStart = data.endIndex - pattern.count
    for candidateStart in start...finalStart where htmlASCIIMatches(
        pattern,
        in: data,
        at: candidateStart,
        caseInsensitive: caseInsensitive
    ) {
        return candidateStart..<(candidateStart + pattern.count)
    }
    return nil
}

private func htmlIsWhitespace(_ byte: UInt8) -> Bool {
    switch byte {
    case ReaderHTMLASCII.space,
         ReaderHTMLASCII.horizontalTab,
         ReaderHTMLASCII.lineFeed,
         ReaderHTMLASCII.carriageReturn,
         ReaderHTMLASCII.formFeed:
        true
    default:
        false
    }
}

private func htmlIsTagNameBoundary(_ byte: UInt8) -> Bool {
    htmlIsWhitespace(byte)
        || byte == ReaderHTMLASCII.greaterThan
        || byte == ReaderHTMLASCII.forwardSlash
}

private func htmlMayStartTag(in data: Data, at tagStart: Int) -> Bool {
    let markerIndex = tagStart + 1
    guard data.indices.contains(markerIndex) else { return false }
    let marker = data[markerIndex]
    return ReaderHTMLASCII.uppercaseLetters.contains(marker)
        || ReaderHTMLASCII.lowercaseLetters.contains(marker)
        || marker == ReaderHTMLASCII.forwardSlash
        || marker == ReaderHTMLASCII.exclamationMark
        || marker == ReaderHTMLASCII.questionMark
}

private func htmlIsScriptTag(
    in data: Data,
    at tagStart: Int,
    isClosing: Bool
) -> Bool {
    guard data.indices.contains(tagStart), data[tagStart] == ReaderHTMLASCII.lessThan else {
        return false
    }
    let slashByteCount = isClosing ? 1 : 0
    let nameStart = tagStart + 1 + slashByteCount
    if isClosing {
        guard data.indices.contains(tagStart + 1),
              data[tagStart + 1] == ReaderHTMLASCII.forwardSlash else {
            return false
        }
    }
    guard htmlASCIIMatches(ReaderHTMLASCII.scriptTagName, in: data, at: nameStart) else {
        return false
    }
    let boundaryIndex = nameStart + ReaderHTMLASCII.scriptTagName.count
    return data.indices.contains(boundaryIndex) && htmlIsTagNameBoundary(data[boundaryIndex])
}

private func htmlTagEnd(in data: Data, startingAt tagStart: Int) -> Int? {
    var quote: UInt8?
    var index = tagStart + 1
    while index < data.endIndex {
        let byte = data[index]
        if let activeQuote = quote {
            if byte == activeQuote { quote = nil }
        } else if byte == ReaderHTMLASCII.singleQuote || byte == ReaderHTMLASCII.doubleQuote {
            quote = byte
        } else if byte == ReaderHTMLASCII.greaterThan {
            return index + 1
        }
        index += 1
    }
    return nil
}

private func htmlClosingScriptTagStart(in data: Data, startingAt start: Int) -> Int? {
    var searchStart = start
    while searchStart < data.endIndex,
          let candidate = data[searchStart...].firstIndex(of: ReaderHTMLASCII.lessThan) {
        if htmlIsScriptTag(in: data, at: candidate, isClosing: true) {
            return candidate
        }
        searchStart = candidate + 1
    }
    return nil
}

@inline(__always)
private func appendLittleEndianUInt64(_ value: UInt64, to bytes: inout [UInt8]) {
    for shift in stride(from: 0, to: UInt64.bitWidth, by: UInt8.bitWidth) {
        bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
    }
}

@inline(__always)
private func readLittleEndianUInt64(from bytes: ArraySlice<UInt8>, cursor: inout Int) -> UInt64? {
    guard cursor <= bytes.endIndex - readerProcessedSegmentSidecarEnvelopeLengthByteCount else {
        return nil
    }
    var value: UInt64 = 0
    for offset in 0..<readerProcessedSegmentSidecarEnvelopeLengthByteCount {
        value |= UInt64(bytes[cursor + offset]) << UInt64(offset * UInt8.bitWidth)
    }
    cursor += readerProcessedSegmentSidecarEnvelopeLengthByteCount
    return value
}
