import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
@preconcurrency import WebKit
import UniformTypeIdentifiers
import SwiftSoup
import SwiftUtilities
import LakeKit

func ebookProcessedSectionMediaBootstrapMarkup() -> Data {
    Data(#"<script type="module" src="ebook://ebook/load/viewer-assets/foliate-js/ebook-package-media.js?v=\#(EbookViewerAssetCache.sessionAssetToken)"></script>"#.utf8)
}

func ebookViewerAssetCacheHeaderFields() -> [String: String] {
    [
        "Cache-Control": "no-store, no-cache, must-revalidate",
        "Pragma": "no-cache",
        "Expires": "0",
    ]
}

func ebookViewerAssetCacheHeaderFields(for url: URL) -> [String: String] {
    if EbookViewerAssetCache.hasCurrentSessionAssetToken(url) {
        return [
            "Cache-Control": "private, max-age=31536000, immutable",
        ]
    }
    return ebookViewerAssetCacheHeaderFields()
}

fileprivate func ebookRequestBodyData(_ request: URLRequest) -> Data? {
    if let body = request.httpBody, !body.isEmpty {
        return body
    }
    guard let stream = request.httpBodyStream else {
        return nil
    }
    stream.open()
    defer { stream.close() }
    let chunkSize = 64 * 1024
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
    defer { buffer.deallocate() }
    var result = Data()
    while stream.hasBytesAvailable {
        let readCount = stream.read(buffer, maxLength: chunkSize)
        if readCount < 0 {
            return nil
        }
        if readCount == 0 {
            break
        }
        result.append(buffer, count: readCount)
    }
    return result.isEmpty ? nil : result
}

fileprivate func ebookEntrySubpath(from url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == "subpath" })?
        .value
}

func ebookURLSchemeTaskPriority(for url: URL) -> TaskPriority {
    guard url.path == "/processed-section" else {
        return .userInitiated
    }
    let isDirectForegroundSection = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .contains(where: { $0.name == "direct" && $0.value == "1" }) == true
    return isDirectForegroundSection ? .userInitiated : .utility
}

func ebookURLStringHasValidPercentEncoding(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    func isHex(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 70)
            || (byte >= 97 && byte <= 102)
    }
    var index = 0
    while index < bytes.count {
        if bytes[index] == UInt8(ascii: "%") {
            guard index + 2 < bytes.count,
                  isHex(bytes[index + 1]),
                  isHex(bytes[index + 2]) else {
                return false
            }
            index += 3
        } else {
            index += 1
        }
    }
    return true
}

/// Returns the canonical package URL only when it is a valid ebook backing URL.
/// The reader file manager owns the path grammar and containment checks, so the
/// scheme handler cannot accidentally accept a source URL that later resolves
/// differently when it is opened from a drive.
func ebookValidatedSourceURL(
    _ url: URL,
    readerFileManager: ReaderFileManager
) -> URL? {
    guard url.scheme == "ebook",
          url.host == "ebook",
          let canonicalReaderURL = readerFileManager.canonicalReaderBackingURL(for: url),
          var components = URLComponents(url: canonicalReaderURL, resolvingAgainstBaseURL: false) else {
        return nil
    }
    // Use the file manager's validated representation as the source of truth
    // for path normalization, then retain ebook as the document scheme.
    components.scheme = "ebook"
    components.host = "ebook"
    components.query = nil
    components.fragment = nil
    return components.url
}

/// Resolves the package source for an endpoint request. WebKit's main document
/// URL is the capability: values supplied by page JavaScript are accepted only
/// when they exactly identify that same package.
func ebookAuthorizedMainDocumentURL(
    for request: URLRequest,
    activePackageURL: URL? = nil,
    readerFileManager: ReaderFileManager
) -> URL? {
    func packageURL(from documentURL: URL?) -> URL? {
        guard let documentURL else { return nil }
        if let packageURL = ebookValidatedSourceURL(
            documentURL,
            readerFileManager: readerFileManager
        ) {
            return packageURL
        }
        guard documentURL.scheme == "ebook",
              documentURL.host == "ebook",
              documentURL.path == "/processed-section",
              let rawSourceURL = URLComponents(url: documentURL, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "sourceURL" })?
                .value,
              ebookURLStringHasValidPercentEncoding(rawSourceURL),
              let sourceURL = URL(string: rawSourceURL) else {
            return nil
        }
        return ebookValidatedSourceURL(sourceURL, readerFileManager: readerFileManager)
    }

    guard let documentPackageURL = packageURL(from: request.mainDocumentURL) else {
        return nil
    }
    let authorizedPackageURL = activePackageURL ?? documentPackageURL
    guard documentPackageURL == authorizedPackageURL else { return nil }

    let requestedSourceURL = request.value(forHTTPHeaderField: "X-Ebook-Source-URL")
    let requestSourceURL = URLComponents(
        url: request.url ?? URL(fileURLWithPath: "/"),
        resolvingAgainstBaseURL: false
    )?
        .queryItems?
        .first(where: { $0.name == "sourceURL" })?
        .value

    for candidateString in [requestedSourceURL, requestSourceURL].compactMap({ $0 }) {
        guard ebookURLStringHasValidPercentEncoding(candidateString),
              let candidateURL = URL(string: candidateString),
              ebookValidatedSourceURL(candidateURL, readerFileManager: readerFileManager)
                == authorizedPackageURL else {
            return nil
        }
    }
    return authorizedPackageURL
}

func ebookHTTPResponse(
    url: URL,
    mimeType: String,
    byteCount: Int,
    textEncodingName: String? = nil,
    additionalHeaderFields: [String: String] = [:]
) -> HTTPURLResponse {
    var contentType = mimeType
    if let textEncodingName {
        contentType += "; charset=\(textEncodingName)"
    }
    var headerFields = additionalHeaderFields
    headerFields["Content-Type"] = contentType
    headerFields["Content-Length"] = "\(byteCount)"
    return HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: headerFields
    )!
}

struct EBookSectionProcessingRequestKey: Hashable, Sendable {
    let contentURLString: String
    let packageSessionID: String?
    let locationUTF8: Data
    let textFingerprint: String
    let processingVariant: EbookProcessingVariant

    init(
        contentURL: URL,
        location: String,
        contentData: Data,
        processingVariant: EbookProcessingVariant,
        packageSessionID: String? = nil
    ) {
        contentURLString = contentURL.absoluteString
        self.packageSessionID = packageSessionID
        locationUTF8 = Data(location.utf8)
        textFingerprint = ebookProcessDataFingerprint(contentData)
        self.processingVariant = processingVariant
    }
}

@inline(__always)
public func ebookProcessTextFingerprint(_ text: String) -> String {
    "\(text.utf8.count)-\(stableHash(text))"
}

@inline(__always)
public func ebookProcessDataFingerprint(_ data: Data) -> String {
    "\(data.count)-\(stableHash(data: data))"
}

fileprivate enum EBookSectionProcessingDeduperError: Error, Sendable, Equatable, LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

actor EBookSectionProcessingDeduper {
    private enum SectionProcessingOutcome: Sendable {
        case success(EbookProcessedSectionPayload)
        case cancelled
        case failure(String)
    }

    private struct Waiter {
        let continuation: CheckedContinuation<SectionProcessingOutcome, Never>
        let didCoalesce: Bool
        let isSpeculative: Bool
    }

    private struct InFlightOperation {
        let id: UInt64
        var isSpeculative: Bool
        var producer: Task<Void, Never>?
        var waiters: [UInt64: Waiter]
    }

    private var inFlightOperationByKey: [EBookSectionProcessingRequestKey: InFlightOperation] = [:]
    private var nextOperationID: UInt64 = 0
    private var nextWaiterID: UInt64 = 0

    private func resolve(_ outcome: SectionProcessingOutcome) throws -> EbookProcessedSectionPayload {
        switch outcome {
        case .success(let payload):
            return payload
        case .cancelled:
            throw CancellationError()
        case .failure(let message):
            throw EBookSectionProcessingDeduperError.failed(message)
        }
    }

#if DEBUG
    func inFlightWaiterCountForTesting(key: EBookSectionProcessingRequestKey) -> Int {
        inFlightOperationByKey[key]?.waiters.values.filter { $0.didCoalesce }.count ?? 0
    }
#endif

    private func complete(
        key: EBookSectionProcessingRequestKey,
        operationID: UInt64,
        outcome: SectionProcessingOutcome
    ) {
        guard let operation = inFlightOperationByKey[key], operation.id == operationID else {
            return
        }
        inFlightOperationByKey.removeValue(forKey: key)
        for waiter in operation.waiters.values {
            waiter.continuation.resume(returning: outcome)
        }
    }

    private func cancelWaiter(
        key: EBookSectionProcessingRequestKey,
        operationID: UInt64,
        waiterID: UInt64
    ) {
        guard var operation = inFlightOperationByKey[key],
              operation.id == operationID,
              let waiter = operation.waiters.removeValue(forKey: waiterID) else {
            return
        }

        let producerToCancel: Task<Void, Never>?
        if operation.waiters.isEmpty {
            inFlightOperationByKey.removeValue(forKey: key)
            producerToCancel = operation.producer
        } else {
            operation.isSpeculative = operation.waiters.values.allSatisfy(\.isSpeculative)
            inFlightOperationByKey[key] = operation
            producerToCancel = nil
        }
        waiter.continuation.resume(returning: .cancelled)
        producerToCancel?.cancel()
    }

    func process(
        key: EBookSectionProcessingRequestKey,
        isSpeculative: Bool = false,
        operation: @Sendable @escaping () async throws -> EbookProcessedSectionPayload
    ) async throws -> (payload: EbookProcessedSectionPayload, didCoalesce: Bool) {
        try Task.checkCancellation()

        nextWaiterID &+= 1
        let waiterID = nextWaiterID
        let operationID: UInt64
        let didCoalesce: Bool

        if !isSpeculative {
            // Cancel any in-flight speculative prewarm for the same book (even for a
            // different section, and even when coalescing with another operation) so it
            // cannot keep holding ebookForegroundSectionGate or race with the
            // authoritative WebKit request over foreground publication.
            let staleSpeculativeKeys = inFlightOperationByKey.compactMap { existingKey, op in
                (op.isSpeculative
                    && existingKey != key
                    && existingKey.contentURLString == key.contentURLString)
                    ? existingKey
                    : nil
            }
            for staleKey in staleSpeculativeKeys {
                if let staleOperation = inFlightOperationByKey.removeValue(forKey: staleKey) {
                    for waiter in staleOperation.waiters.values {
                        waiter.continuation.resume(returning: .cancelled)
                    }
                    staleOperation.producer?.cancel()
                }
            }
        }

        if var existingOperation = inFlightOperationByKey[key] {
            if !isSpeculative && existingOperation.isSpeculative {
                existingOperation.isSpeculative = false
                inFlightOperationByKey[key] = existingOperation
            }
            operationID = existingOperation.id
            didCoalesce = true
        } else {
            if isSpeculative {
                let hasAuthoritativeInFlight = inFlightOperationByKey.contains { existingKey, op in
                    !op.isSpeculative
                        && existingKey.contentURLString == key.contentURLString
                }
                if hasAuthoritativeInFlight {
                    throw CancellationError()
                }
            }
            nextOperationID &+= 1
            operationID = nextOperationID
            didCoalesce = false
            inFlightOperationByKey[key] = InFlightOperation(
                id: operationID,
                isSpeculative: isSpeculative,
                producer: nil,
                waiters: [:]
            )

            let processingSource = EbookPackageProcessingContext.source
            let producer = Task { [operation, processingSource] in
                let outcome: SectionProcessingOutcome
                do {
                    outcome = .success(try await EbookPackageProcessingContext.$source.withValue(processingSource) {
                        try await operation()
                    })
                } catch is CancellationError {
                    outcome = .cancelled
                } catch {
                    outcome = .failure(error.localizedDescription)
                }
                self.complete(key: key, operationID: operationID, outcome: outcome)
            }
            if var currentOperation = inFlightOperationByKey[key],
               currentOperation.id == operationID {
                currentOperation.producer = producer
                inFlightOperationByKey[key] = currentOperation
            } else {
                producer.cancel()
            }
        }

        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SectionProcessingOutcome, Never>) in
                guard var currentOperation = inFlightOperationByKey[key],
                      currentOperation.id == operationID else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                guard !Task.isCancelled else {
                    if currentOperation.waiters.isEmpty {
                        inFlightOperationByKey.removeValue(forKey: key)
                        currentOperation.producer?.cancel()
                    } else {
                        currentOperation.isSpeculative = currentOperation.waiters.values.allSatisfy(\.isSpeculative)
                        inFlightOperationByKey[key] = currentOperation
                    }
                    continuation.resume(returning: .cancelled)
                    return
                }
                currentOperation.waiters[waiterID] = Waiter(
                    continuation: continuation,
                    didCoalesce: didCoalesce,
                    isSpeculative: isSpeculative
                )
                currentOperation.isSpeculative = currentOperation.waiters.values.allSatisfy(\.isSpeculative)
                inFlightOperationByKey[key] = currentOperation
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(
                    key: key,
                    operationID: operationID,
                    waiterID: waiterID
                )
            }
        }

        try Task.checkCancellation()
        return (try resolve(response), didCoalesce)
    }
}

public enum EBookNativeSectionPageStatsOutcome: Equatable, Sendable {
    /// Native processing produced and published an authoritative section row.
    case produced
    /// This section cannot produce page stats for the current processing contract.
    /// Retrying without a causal contract change would repeat the same result.
    case unsupported
}

public struct EBookNativeSectionPrewarmResult: Equatable, Sendable {
    public let sectionHref: String
    public let requestBytes: Int
    public let responseBytes: Int
    public let pageStatsRequested: Bool
    public let pageStatsOutcome: EBookNativeSectionPageStatsOutcome

    public init(
        sectionHref: String,
        requestBytes: Int,
        responseBytes: Int,
        pageStatsRequested: Bool = true,
        pageStatsOutcome: EBookNativeSectionPageStatsOutcome = .unsupported
    ) {
        self.sectionHref = sectionHref
        self.requestBytes = requestBytes
        self.responseBytes = responseBytes
        self.pageStatsRequested = pageStatsRequested
        self.pageStatsOutcome = pageStatsOutcome
    }
}

public actor EBookProcessingActor {
    private let ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter?
    private let ebookTextProcessor: EbookTextProcessor?
    private let processReadabilityContent: EbookReadabilityContentProcessor?
    private let processHTMLDocument: EbookHTMLDocumentProcessor?
    private let processHTMLBytes: EbookHTMLBytesProcessor?
    private let processHTML: EbookHTMLProcessor?
    
    public init(
        ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter? = nil,
        ebookTextProcessor: EbookTextProcessor?,
        processReadabilityContent: EbookReadabilityContentProcessor?,
        processHTMLDocument: EbookHTMLDocumentProcessor?,
        processHTMLBytes: EbookHTMLBytesProcessor?,
        processHTML: EbookHTMLProcessor?
    ) {
        self.ebookProcessedTextCacheWriter = ebookProcessedTextCacheWriter
        self.ebookTextProcessor = ebookTextProcessor
        self.processReadabilityContent = processReadabilityContent
        self.processHTMLDocument = processHTMLDocument
        self.processHTMLBytes = processHTMLBytes
        self.processHTML = processHTML
    }

    public func prewarm(
        contentURL: URL,
        sectionHref: String,
        source: ReaderPackageEntrySource
    ) async throws -> EBookNativeSectionPrewarmResult {
        try Task.checkCancellation()
        let entryData = try source.readEntry(subpath: sectionHref)
        let entryText = ReaderPackageEntrySource.decodeText(entryData)
        let processedPayload = try await process(
            contentURL: contentURL,
            location: sectionHref,
            text: entryText,
            contentFingerprint: ebookProcessDataFingerprint(entryData),
            isCacheWarmer: true
        )
        return EBookNativeSectionPrewarmResult(
            sectionHref: sectionHref,
            requestBytes: entryData.count,
            responseBytes: processedPayload.combinedByteCount
        )
    }
    
    public func process(
        contentURL: URL,
        location: String,
        text: String,
        contentFingerprint: String? = nil,
        isCacheWarmer: Bool
    ) async throws -> EbookProcessedSectionPayload {
        try Task.checkCancellation()
        let resolvedContentFingerprint = contentFingerprint ?? ebookProcessTextFingerprint(text)
        guard let ebookTextProcessor else {
            return EbookProcessedSectionPayload(
                documentHTML: Data(text.utf8),
                segmentSidecar: Data()
            )
        }

        let result = try await ebookTextProcessor(
            contentURL,
            location,
            text,
            resolvedContentFingerprint,
            isCacheWarmer,
            processReadabilityContent,
            processHTMLDocument,
            processHTMLBytes,
            processHTML
        )
        try Task.checkCancellation()
        if !isCacheWarmer,
           ebookProcessedSectionPayloadHasDurableSegmentIdentities(result),
           let ebookProcessedTextCacheWriter {
            // Publish to the foreground memory cache before returning the response.
            // The writer detaches its persisted write internally, so awaiting it here
            // prevents an immediate reload from racing an unstarted utility task
            // without putting disk I/O on the visible processing path.
            await ebookProcessedTextCacheWriter(contentURL, location, resolvedContentFingerprint, result)
        }
        try Task.checkCancellation()
        return result
    }
}

fileprivate actor EBookLoadingActor {
    enum EbookLoadingError: Error {
        case fileNotFound
    }
    /// Returns an `HTTPURLResponse` and data for a bundled viewer HTML file at the given path.
    func loadViewerFile(
        at viewerHtmlPath: String,
        originalURL: URL,
        sharedFontCSSBase64 _: String?,
        sharedFontCSSBase64Provider _: (() async -> String?)?
    ) async throws -> (HTTPURLResponse, Data) {
        let shouldEnablePageTurnInteractionDiagnostic: Bool = {
#if DEBUG
            ProcessInfo.processInfo.environment["MANABI_PAGE_TURN_INTERACTION_DIAGNOSTIC"] == "1"
#else
            false
#endif
        }()
        let shouldEnableProgressAdmissionDiagnostic: Bool = {
#if DEBUG
            ProcessInfo.processInfo.environment["MANABI_EBOOK_PROGRESS_ADMISSION_DIAGNOSTIC"] == "1"
#else
            false
#endif
        }()
        let data: Data
        if shouldEnablePageTurnInteractionDiagnostic || shouldEnableProgressAdmissionDiagnostic {
            let baseHTMLData = try EbookViewerAssetCache.shared.viewerHTMLAsset()?.data
            var html: String
            if let baseHTMLData, let decoded = String(data: baseHTMLData, encoding: .utf8) {
                html = decoded
            } else {
                html = try String(contentsOfFile: viewerHtmlPath, encoding: .utf8)
            }
            let diagnosticPayload = """
            <script>
            (function() {
                try {
                    globalThis.manabiPageTurnInteractionDiagnostic = \(shouldEnablePageTurnInteractionDiagnostic);
                    if (\(shouldEnableProgressAdmissionDiagnostic)) {
                        const stages = new Set([
                            'ebook.confirmedProgress.rejected', 'ebook.confirmedProgress.turn',
                            'ebook.updateReadingProgress.rejected',
                            'ebook.updateReadingProgress.dispatch',
                            'ebook.relocate.progressAdmission',
                            'ebook.positionSave.userInput'
                        ]);
                        const fields = new Set([
                            'stage', 'reason', 'source', 'closed', 'hasLoadedLastPosition', 'observationOnly', 'ownerCurrent',
                            'restoreInProgress', 'suppressNextSave', 'requiresUserInput',
                            'hasProducerOwner', 'hasBookScope', 'locationRevision',
                            'capturedRevision', 'currentRevision', 'sectionIndex',
                            'documentMismatch', 'sectionMismatch', 'locationCFIMismatch',
                            'locationFractionMismatch'
                        ]);
                        globalThis.__manabiRestoreDebugLog = (stage, payload = {}) => {
                            if (!stages.has(stage)) return;
                            const safe = {};
                            for (const [key, value] of Object.entries(payload)) {
                                if (!fields.has(key)) continue;
                                if (typeof value === 'boolean' || Number.isFinite(value)) safe[key] = value;
                                else if (['stage', 'reason', 'source'].includes(key) && typeof value === 'string') {
                                    safe[key] = value.slice(0, 80);
                                }
                            }
                            window.webkit?.messageHandlers?.readerConsoleLog?.postMessage({
                                severity: 'debug',
                                arguments: '# READER ebook-progress-boundary stage=' + stage + ' ' + JSON.stringify(safe)
                            });
                        };
                    }
                } catch (err) {
                    console.error('Failed to enable page-turn interaction diagnostic flag', err);
                }
            })();
            </script>
            """
            if let range = html.range(of: "</body>", options: .caseInsensitive) {
                html.replaceSubrange(range, with: diagnosticPayload + "</body>")
            } else {
                html.append(diagnosticPayload)
            }
            guard let encodedHTML = html.data(using: .utf8) else {
                throw EbookLoadingError.fileNotFound
            }
            data = encodedHTML
        } else {
            data = try EbookViewerAssetCache.shared.viewerHTMLAsset()?.data
                ?? EbookViewerAssetCache.shared.data(for: URL(fileURLWithPath: viewerHtmlPath))
        }
        let response = ebookHTTPResponse(
            url: originalURL,
            mimeType: "text/html",
            byteCount: data.count,
            textEncodingName: "utf-8",
            // Viewer URLs are stable across app updates. They cannot be
            // advertised as immutable until the resource revision is part of
            // the URL itself.
            additionalHeaderFields: ebookViewerAssetCacheHeaderFields()
        )
        return (response, data)
    }
}

fileprivate struct EBookEntriesResponse: Codable, Sendable {
    let entries: [ReaderPackageEntryMetadata]
    let packageDocumentPath: String?
    let preloadedTextEntries: [String: String]?
}

@globalActor
public actor EbookURLSchemeActor {
    public static let shared = EbookURLSchemeActor()
    
    public init() { }
}

public typealias EbookDocumentTransform = @Sendable (SwiftSoup.Document) async -> SwiftSoup.Document
public typealias EbookReadabilityContentProcessor = @Sendable (String, URL, URL?, Bool, Bool, String?, EbookDocumentTransform) async throws -> SwiftSoup.Document
public enum EbookReaderProcessingCompletion: UInt8, Sendable {
    case incomplete
    case completed
}

public struct EbookProcessedDocumentPayload: Sendable {
    public let documentHTML: [UInt8]
    public let canonicalSegmentSidecar: Data?
    public let processingCompletion: EbookReaderProcessingCompletion

    public init(
        documentHTML: [UInt8],
        canonicalSegmentSidecar: Data? = nil,
        processingCompletion: EbookReaderProcessingCompletion = .incomplete
    ) {
        self.documentHTML = documentHTML
        self.canonicalSegmentSidecar = canonicalSegmentSidecar
        self.processingCompletion = processingCompletion
    }
}

public typealias EbookHTMLDocumentProcessor = @Sendable (
    SwiftSoup.Document,
    Bool,
    EbookReaderProcessingCompletionProof
) async throws -> EbookProcessedSectionPayload
public typealias EbookHTMLBytesProcessor = @Sendable ([UInt8], Bool) async -> [UInt8]
public typealias EbookHTMLProcessor = @Sendable (String, Bool) async -> String
public typealias EbookTextProcessor = @Sendable (URL, String, String, String?, Bool, EbookReadabilityContentProcessor?, EbookHTMLDocumentProcessor?, EbookHTMLBytesProcessor?, EbookHTMLProcessor?) async throws -> EbookProcessedSectionPayload
public typealias EbookProcessedTextCacheReader = @Sendable (URL, String, String) async throws -> EbookProcessedSectionPayload?
public typealias EbookProcessedTextCacheWriter = @Sendable (URL, String, String, EbookProcessedSectionPayload) async -> Void
public typealias EbookForegroundSectionGate = @Sendable (@escaping @Sendable () async throws -> EbookProcessedSectionPayload) async throws -> EbookProcessedSectionPayload
public typealias EbookSectionPresentationProvider = @Sendable () async -> EbookSectionPresentation
public typealias EbookSectionContextProvider = @Sendable () async -> (variant: EbookProcessingVariant, presentation: EbookSectionPresentation)
public typealias EbookResponseTrackingStatusDecorator = @Sendable (URL, String, Data, EbookSectionPresentation?) async -> Data

/// Only the sidecar sent with this response may supply its initial highlights.
/// Two concurrent requests can have identical URLs and different editions.
@_spi(ReaderProcessing)
public enum EbookResponseTrackingContext {
    @TaskLocal public static var segmentSidecar: Data?
    @TaskLocal public static var directSectionLocation: String?

    static func decorate(
        payload: EbookProcessedSectionPayload,
        contentURL: URL,
        section: String,
        presentation: EbookSectionPresentation?,
        using decorator: EbookResponseTrackingStatusDecorator
    ) async -> Data {
        guard payload.isAuthoritativelyProcessed, !payload.segmentSidecar.isEmpty,
              !Task.isCancelled else { return payload.documentHTML }
        if let isCurrent = presentation?.initialPaintIsCurrent, !(await isCurrent()) {
            return payload.documentHTML
        }
        let decorated = await $segmentSidecar.withValue(payload.segmentSidecar) {
            await decorator(contentURL, section, payload.documentHTML, presentation)
        }
        if let isCurrent = presentation?.initialPaintIsCurrent, !(await isCurrent()) {
            return payload.documentHTML
        }
        return Task.isCancelled ? payload.documentHTML : decorated
    }
}
public typealias SharedFontCSSBase64Provider = @Sendable () async -> String?

struct EbookProcessedSectionCacheProbeResult: Sendable {
    let payload: EbookProcessedSectionPayload?
    let outcome: String
}

func probeEbookProcessedSectionCache(
    reader: EbookProcessedTextCacheReader?,
    contentURL: URL,
    location: String,
    contentFingerprint: String
) async throws -> EbookProcessedSectionCacheProbeResult {
    try Task.checkCancellation()
    guard let reader else {
        return EbookProcessedSectionCacheProbeResult(payload: nil, outcome: "unavailable")
    }

    do {
        let candidate = try await reader(contentURL, location, contentFingerprint)
        try Task.checkCancellation()
        let payload = candidate.flatMap {
            ebookProcessedSectionPayloadHasDurableSegmentIdentities($0) ? $0 : nil
        }
        return EbookProcessedSectionCacheProbeResult(
            payload: payload,
            outcome: payload == nil ? "miss" : "hit"
        )
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        try Task.checkCancellation()
        return EbookProcessedSectionCacheProbeResult(
            payload: nil,
            outcome: "error:\(String(describing: type(of: error)))"
        )
    }
}

/// Resource access captured synchronously at WKURLSchemeTask receipt. Never
/// select a replacement session after waiting for the processing actor/cache.
private struct EbookCapturedPackageRead: Sendable {
    let access: ReaderEBookServingAccess
    var sourceURL: URL { access.sourceURL }
    var lease: ReaderEBookServingLease? { access.lease }
    func validate() throws { try access.validate() }

    func source(readerFileManager: ReaderFileManager) async throws -> EbookResolvedPackageSource {
        try validate()
        if let lease { return .bound(lease) }
        let source = try await ReaderPackageEntrySourceCache.shared.cachedSource(
            forPackageURL: sourceURL, readerFileManager: readerFileManager
        )
        try validate()
        return .legacy(source)
    }
}

private enum EbookResolvedPackageSource: Sendable {
    case legacy(ReaderPackageEntrySourceCache.CachedSource)
    case bound(ReaderEBookServingLease)

    var entries: [ReaderPackageEntryMetadata] {
        switch self {
        case let .legacy(source): return source.entries
        case let .bound(lease): return lease.package.entries
        }
    }
    func entrySize(subpath: String) -> Int? {
        switch self {
        case let .legacy(source): return source.entrySize(subpath: subpath)
        case let .bound(lease): return lease.package.entrySize(subpath: subpath)
        }
    }
    var generationID: String {
        switch self {
        case let .legacy(source): return source.generationID
        case let .bound(lease): return lease.generationID
        }
    }
    func readEntry(subpath: String) throws -> Data {
        switch self {
        case let .legacy(source): return try source.readEntry(subpath: subpath)
        case let .bound(lease): return try lease.readCachedEntry(subpath: subpath)
        }
    }
    func readNativeResource(subpath: String) throws -> Data {
        switch self {
        case let .legacy(source): return try source.readNativeResource(subpath: subpath)
        case let .bound(lease): return try lease.readNativeResource(subpath: subpath)
        }
    }
    func mimeType(subpath: String, data: Data, nativeResource: Bool = false) throws -> ReaderPackageEntryResponseMetadata {
        switch self {
        case let .legacy(source): return try source.mimeType(subpath: subpath, data: data)
        case let .bound(lease):
            if nativeResource { return try lease.nativeResourceMetadata(subpath: subpath, data: data) }
            return try lease.metadata(subpath: subpath, data: data)
        }
    }
}

public final class EbookURLSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated(unsafe) var ebookProcessedTextCacheReader: EbookProcessedTextCacheReader?
    nonisolated(unsafe) var ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter?
    nonisolated(unsafe) var ebookForegroundSectionGate: EbookForegroundSectionGate?
    nonisolated(unsafe) var ebookTextProcessor: EbookTextProcessor?
    nonisolated(unsafe) var ebookProcessingVariantProvider: EbookProcessingVariantProvider?
    nonisolated(unsafe) var ebookSectionPresentationProvider: EbookSectionPresentationProvider?
    nonisolated(unsafe) var ebookSectionContextProvider: EbookSectionContextProvider?
    nonisolated(unsafe) var ebookResponseTrackingStatusDecorator: EbookResponseTrackingStatusDecorator?
    public var readerFileManager: ReaderFileManager?
    nonisolated(unsafe) var processReadabilityContent: EbookReadabilityContentProcessor?
    nonisolated(unsafe) var processHTMLDocument: EbookHTMLDocumentProcessor?
    nonisolated(unsafe) var processHTMLBytes: EbookHTMLBytesProcessor?
    nonisolated(unsafe) var processHTML: EbookHTMLProcessor?
    nonisolated(unsafe) public var sharedFontCSSBase64: String?
    nonisolated(unsafe) var sharedFontCSSBase64Provider: SharedFontCSSBase64Provider?
    nonisolated(unsafe) public var sharedReaderFontAsset: SharedReaderFontAsset?

    private let packageSessionBinding = ReaderEBookServingSessionBinding()
    public var packageSessions: ReaderEBookServingSessionStore {
        get { packageSessionBinding.currentStore }
        set { packageSessionBinding.replace(with: newValue) }
    }

    private let schemeTaskCompletionOwnership = URLSchemeTaskCompletionOwnership()
    private let sectionProcessingDeduper = EBookSectionProcessingDeduper()
    private let activePackageURLLock = NSLock()
    nonisolated(unsafe) private var activePackageURL: URL?
    
    enum CustomSchemeHandlerError: Error {
        case fileNotFound
    }

    public override init() {
        super.init()
    }

    /// Synchronously maps `ebook-viewer.html` (~49KB) into the in-memory asset cache.
    public static func prewarmViewerHTMLNow() {
        _ = try? EbookViewerAssetCache.shared.viewerHTMLAsset()
    }

    public static let readerStylesheetWebPath = EbookViewerAssetCache.readerStylesheetWebPath
    public static let readerEbookScriptWebPath = EbookViewerAssetCache.readerEbookScriptWebPath
    public static let readerEbookLookupScriptWebPath = EbookViewerAssetCache.readerEbookLookupScriptWebPath
    public static let readerEbookManualReadScriptWebPath = EbookViewerAssetCache.readerEbookManualReadScriptWebPath
    public static let readerEbookReadAloudScriptWebPath = EbookViewerAssetCache.readerEbookReadAloudScriptWebPath
    public static let readerVerticalWritingScriptWebPath = EbookViewerAssetCache.readerVerticalWritingScriptWebPath
    public static var viewerAssetSessionToken: String { EbookViewerAssetCache.sessionAssetToken }
    public static let vendorTippyWebPath = EbookViewerAssetCache.vendorTippyWebPath
    public static let vendorDOMPurifyWebPath = EbookViewerAssetCache.vendorDOMPurifyWebPath

    public static func registerSharedReaderStylesheetData(_ data: Data) {
        EbookViewerAssetCache.shared.registerReaderStylesheetData(data)
    }

    public static func registerSharedReaderStylesheetProvider(
        _ loader: @escaping @Sendable () -> Data?
    ) {
        EbookViewerAssetCache.shared.registerExternalViewerAssetProvider(
            webPath: EbookViewerAssetCache.readerStylesheetWebPath,
            mimeType: "text/css",
            textEncodingName: "utf-8",
            loader: loader
        )
    }

    public static func registerSharedViewerAssetData(
        _ data: Data,
        forWebPath webPath: String,
        mimeType: String,
        textEncodingName: String? = "utf-8"
    ) {
        EbookViewerAssetCache.shared.registerExternalViewerAsset(
            webPath: webPath,
            data: data,
            mimeType: mimeType,
            textEncodingName: textEncodingName
        )
    }

    public static func registerSharedViewerAssetProvider(
        forWebPath webPath: String,
        mimeType: String,
        textEncodingName: String? = "utf-8",
        loader: @escaping @Sendable () -> Data?
    ) {
        EbookViewerAssetCache.shared.registerExternalViewerAssetProvider(
            webPath: webPath,
            mimeType: mimeType,
            textEncodingName: textEncodingName,
            loader: loader
        )
    }

    public static func prewarmSharedViewerAsset(forWebPath webPath: String) {
        EbookViewerAssetCache.shared.prewarmExternalViewerAsset(forWebPath: webPath)
    }

    /// Synchronously maps `ebook-viewer.bundle.js` into the in-memory asset cache.
    /// Safe to call off the main actor.
    public static func prewarmViewerBundleNow() {
        for relativePath in EbookViewerAssetCache.prewarmModuleRelativePaths {
            if let url = URL(string: "ebook://ebook/load/viewer-assets/\(relativePath)") {
                _ = try? EbookViewerAssetCache.shared.asset(forWebURL: url)
            }
        }
    }

    /// Synchronously loads `ebook-viewer.html` and `ebook-viewer.bundle.js` into
    /// the in-memory asset cache. Safe to call off the main actor.
    public static func prewarmViewerAssetsNow() {
        prewarmViewerHTMLNow()
        prewarmViewerBundleNow()
    }

    nonisolated private static var hasViewerHTMLDiagnosticsEnabled: Bool {
#if DEBUG
        let env = ProcessInfo.processInfo.environment
        return env["MANABI_PAGE_TURN_INTERACTION_DIAGNOSTIC"] == "1"
            || env["MANABI_EBOOK_PROGRESS_ADMISSION_DIAGNOSTIC"] == "1"
#else
        false
#endif
    }

    func processSectionForRequest(
        key: EBookSectionProcessingRequestKey,
        isSpeculative: Bool = false,
        operation: @Sendable @escaping () async throws -> EbookProcessedSectionPayload
    ) async throws -> (payload: EbookProcessedSectionPayload, didCoalesce: Bool) {
        try await sectionProcessingDeduper.process(
            key: key,
            isSpeculative: isSpeculative,
            operation: operation
        )
    }

    @discardableResult
    private func finishActiveTask(
        _ urlSchemeTask: WKURLSchemeTask,
        requiring packageRead: EbookCapturedPackageRead? = nil,
        response: URLResponse,
        data: Data? = nil
    ) -> Bool {
        do { try packageRead?.validate() }
        catch { return failActiveTask(urlSchemeTask, error: error) }
        guard schemeTaskCompletionOwnership.isActive(urlSchemeTask as AnyObject) else {
            return false
        }
        urlSchemeTask.didReceive(response)
        if let data {
            guard schemeTaskCompletionOwnership.isActive(urlSchemeTask as AnyObject) else {
                return false
            }
            urlSchemeTask.didReceive(data)
        }
        guard schemeTaskCompletionOwnership.claimCompletion(urlSchemeTask as AnyObject) else {
            return false
        }
        urlSchemeTask.didFinish()
        return true
    }

    @discardableResult
    private func failActiveTask(
        _ urlSchemeTask: WKURLSchemeTask,
        error: Error
    ) -> Bool {
        guard schemeTaskCompletionOwnership.claimCompletion(urlSchemeTask as AnyObject) else {
            return false
        }
        urlSchemeTask.didFailWithError(error)
        return true
    }
    
    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        schemeTaskCompletionOwnership.cancel(urlSchemeTask as AnyObject)
    }
    
    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        schemeTaskCompletionOwnership.begin(urlSchemeTask as AnyObject)
        
        let request = urlSchemeTask.request
        guard let url = request.url else {
            failActiveTask(urlSchemeTask, error: CustomSchemeHandlerError.fileNotFound)
            return
        }
        let sharedReaderFontAsset = self.sharedReaderFontAsset
        if let fontResponse = sharedReaderFontResponse(
            for: url,
            asset: sharedReaderFontAsset
        ) {
            finishActiveTask(
                urlSchemeTask,
                response: fontResponse.response,
                data: fontResponse.data
            )
            return
        }
        if url.path.hasPrefix(ReaderExternalSegmentSidecarScheme.ebook.endpointPathPrefix) {
            guard let sidecar = readerExternalSegmentSidecarResponse(
                for: url,
                scheme: .ebook
            ) else {
                failActiveTask(urlSchemeTask, error: CustomSchemeHandlerError.fileNotFound)
                return
            }
            finishActiveTask(
                urlSchemeTask,
                response: sidecar.response,
                data: sidecar.data
            )
            return
        }
        if url.scheme == "ebook",
           url.host == "ebook",
           let cachedAsset = EbookViewerAssetCache.shared.cachedAsset(forWebURL: url) {
            let response = ebookHTTPResponse(
                url: url,
                mimeType: cachedAsset.mimeType,
                byteCount: cachedAsset.data.count,
                textEncodingName: cachedAsset.textEncodingName,
                // Revisioned URLs (`?v=<sessionAssetToken>`) are safe for
                // process-scoped WebKit MemoryCache reuse; unrevisioned URLs stay no-store.
                additionalHeaderFields: ebookViewerAssetCacheHeaderFields(for: url)
            )
            finishActiveTask(
                urlSchemeTask,
                response: response,
                data: cachedAsset.data
            )
            return
        }
        if url.scheme == "ebook",
           url.host == "ebook",
           url.path.hasPrefix("/load/viewer-assets/") {
            let workTask = Task.detached(priority: ebookURLSchemeTaskPriority(for: url)) { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled else { return }
                if let cachedAsset = try? EbookViewerAssetCache.shared.asset(forWebURL: url) {
                    guard !Task.isCancelled else { return }
                    let response = ebookHTTPResponse(
                        url: url,
                        mimeType: cachedAsset.mimeType,
                        byteCount: cachedAsset.data.count,
                        textEncodingName: cachedAsset.textEncodingName,
                        // Revisioned URLs (`?v=<sessionAssetToken>`) are safe for
                        // process-scoped WebKit MemoryCache reuse; unrevisioned URLs stay no-store.
                        additionalHeaderFields: ebookViewerAssetCacheHeaderFields(for: url)
                    )
                    await { @MainActor in
                        self.finishActiveTask(
                            urlSchemeTask,
                            response: response,
                            data: cachedAsset.data
                        )
                    }()
                } else {
                    guard !Task.isCancelled else { return }
                    await { @MainActor in
                        self.failActiveTask(
                            urlSchemeTask,
                            error: CustomSchemeHandlerError.fileNotFound
                        )
                    }()
                }
            }
            schemeTaskCompletionOwnership.attachCancellation(
                urlSchemeTask as AnyObject,
                cancellation: { workTask.cancel() }
            )
            return
        }
        guard let readerFileManager else {
            print("Error: Missing ReaderFileManager in EbookURLSchemeHandler")
            failActiveTask(urlSchemeTask, error: CustomSchemeHandlerError.fileNotFound)
            return
        }
        if let requestedPackageURL = ebookValidatedSourceURL(
            url,
            readerFileManager: readerFileManager
        ) {
            let mainDocumentPackageURL = request.mainDocumentURL.flatMap {
                ebookValidatedSourceURL($0, readerFileManager: readerFileManager)
            }
            if request.mainDocumentURL == nil
                || mainDocumentPackageURL == requestedPackageURL {
                // This handler belongs to one WebView. Update the package binding
                // synchronously on MainActor before any subresource task starts so
                // an older book's detached task cannot overwrite a newer navigation.
                setActivePackageURL(requestedPackageURL)
            }
        }
        if url.scheme == "ebook",
           url.host == "ebook",
           url.pathComponents.starts(with: ["/", "load"]),
           !url.path.hasPrefix("/load/viewer-assets/"),
           url.query == nil,
           request.value(forHTTPHeaderField: "X-Ebook-Package-Session") == nil,
           !Self.hasViewerHTMLDiagnosticsEnabled,
           let cachedHTML = EbookViewerAssetCache.shared.cachedViewerHTMLAsset() {
            let response = ebookHTTPResponse(
                url: url,
                mimeType: cachedHTML.mimeType,
                byteCount: cachedHTML.data.count,
                textEncodingName: cachedHTML.textEncodingName,
                additionalHeaderFields: ebookViewerAssetCacheHeaderFields()
            )
            finishActiveTask(
                urlSchemeTask,
                response: response,
                data: cachedHTML.data
            )
            return
        }
        let packageRead: EbookCapturedPackageRead?
        do { packageRead = try capturePackageRead(request, readerFileManager: readerFileManager) }
        catch {
            failActiveTask(urlSchemeTask, error: error)
            return
        }
        let ebookProcessedTextCacheReader = self.ebookProcessedTextCacheReader
        let ebookProcessedTextCacheWriter = self.ebookProcessedTextCacheWriter
        let ebookForegroundSectionGate = self.ebookForegroundSectionGate
        let ebookTextProcessor = self.ebookTextProcessor
        let ebookProcessingVariantProvider = self.ebookProcessingVariantProvider
        let ebookSectionPresentationProvider = self.ebookSectionPresentationProvider
        let ebookSectionContextProvider = self.ebookSectionContextProvider
        let ebookResponseTrackingStatusDecorator = self.ebookResponseTrackingStatusDecorator
        let processReadabilityContent = self.processReadabilityContent
        let processHTMLDocument = self.processHTMLDocument
        let processHTMLBytes = self.processHTMLBytes
        let processHTML = self.processHTML
        let sharedFontCSSBase64 = self.sharedFontCSSBase64
        let sharedFontCSSBase64Provider = self.sharedFontCSSBase64Provider

        
        let workTask = Task.detached(priority: ebookURLSchemeTaskPriority(for: url)) { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            if let packageRead, packageRead.lease == nil,
               self.validatedMainDocumentURL(for: request, readerFileManager: readerFileManager)
                != packageRead.sourceURL {
                await { @MainActor in
                    self.failActiveTask(urlSchemeTask, error: CustomSchemeHandlerError.fileNotFound)
                }()
                return
            }
            if url.path == "/processed-section" {
                guard let sectionRequest = ebookDirectSectionRequest(from: url),
                      let capturedRead = packageRead,
                      sectionRequest.sourceURL == capturedRead.sourceURL else {
                    await { @MainActor in
                        self.failActiveTask(
                            urlSchemeTask,
                            error: CustomSchemeHandlerError.fileNotFound
                        )
                    }()
                    return
                }

                let mainDocumentURL = capturedRead.sourceURL
                let sectionHref = sectionRequest.subpath

                let requestStartedAt = Date()
                do {
                    try Task.checkCancellation()
                    let processingVariant: EbookProcessingVariant?
                    let sectionPresentation: EbookSectionPresentation?
                    let cachedSource: EbookResolvedPackageSource
                    if let ebookSectionContextProvider {
                        async let sectionContextTask = ebookSectionContextProvider()
                        async let cachedSourceTask = capturedRead.source(readerFileManager: readerFileManager)
                        let sectionContext = await sectionContextTask
                        processingVariant = sectionContext.variant
                        sectionPresentation = sectionContext.presentation
                        cachedSource = try await cachedSourceTask
                    } else {
                        async let processingVariantTask = ebookProcessingVariantProvider?()
                        async let sectionPresentationTask = ebookSectionPresentationProvider?()
                        async let cachedSourceTask = capturedRead.source(readerFileManager: readerFileManager)
                        processingVariant = await processingVariantTask
                        sectionPresentation = await sectionPresentationTask
                        cachedSource = try await cachedSourceTask
                    }
                    try Task.checkCancellation()
                    let processingSource = capturedRead.lease.map { lease in
                        EbookPackageProcessingSource(lease: lease) {
                            try capturedRead.validate()
                        }
                    }
                    try await EbookPackageProcessingContext.$source.withValue(processingSource) {
                    try await EbookProcessingVariantContext.$current.withValue(processingVariant) {
                    let isDirectSectionLoad = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?
                        .contains(where: { $0.name == "direct" && $0.value == "1" }) == true
                    try Task.checkCancellation()
                    let sourceReadyElapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
                    let sourceData = try cachedSource.readEntry(subpath: sectionHref)
                    try Task.checkCancellation()
                    let sourceReadElapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000) - sourceReadyElapsedMs
                    let didCoalesce: Bool
                    let cacheOutcome: String
                    let processRequestKey = EBookSectionProcessingRequestKey(
                        contentURL: mainDocumentURL,
                        location: sectionHref,
                        contentData: sourceData,
                        processingVariant: processingVariant ?? .unspecified,
                        packageSessionID: packageRead?.lease?.id
                    )
                    let cacheProbeStartedAt = Date()
                    let cacheProbe = try await EbookResponseTrackingContext.$directSectionLocation.withValue(isDirectSectionLoad ? sectionHref : nil) {
                        try await probeEbookProcessedSectionCache(
                            reader: ebookProcessedTextCacheReader,
                            contentURL: mainDocumentURL,
                            location: sectionHref,
                            contentFingerprint: processRequestKey.textFingerprint
                        )
                    }
                    let cachedPayload = cacheProbe.payload
                    let cacheProbeOutcome = cacheProbe.outcome
                    let cacheProbeElapsedMs = Int(Date().timeIntervalSince(cacheProbeStartedAt) * 1000)
                    let processedPayload: EbookProcessedSectionPayload
                    if let ebookTextProcessor {
                        if let cachedPayload {
                            processedPayload = cachedPayload
                            didCoalesce = false
                            cacheOutcome = "final-direct-hit"
                        } else {
                            let sourceText = ReaderPackageEntrySource.decodeText(sourceData)
                            let processedResult = try await self.runSectionProcessing(
                                key: processRequestKey,
                                mainDocumentURL: mainDocumentURL,
                                sectionHref: sectionHref,
                                sourceText: sourceText,
                                isSpeculative: false,
                                isDirectSectionLoad: isDirectSectionLoad,
                                capturedRead: capturedRead,
                                ebookProcessedTextCacheWriter: ebookProcessedTextCacheWriter,
                                ebookForegroundSectionGate: ebookForegroundSectionGate,
                                ebookTextProcessor: ebookTextProcessor,
                                processReadabilityContent: processReadabilityContent,
                                processHTMLDocument: processHTMLDocument,
                                processHTMLBytes: processHTMLBytes,
                                processHTML: processHTML
                            )
                            processedPayload = processedResult.payload
                            didCoalesce = processedResult.didCoalesce
                            if processedPayload.isAuthoritativelyProcessed {
                                cacheOutcome = processedResult.didCoalesce
                                    ? "final-miss-coalesced"
                                    : "final-miss-processed"
                            } else {
                                cacheOutcome = processedResult.didCoalesce
                                    ? "final-miss-coalesced-fallback"
                                    : "final-miss-fallback"
                            }
                        }
                    } else {
                        throw CustomSchemeHandlerError.fileNotFound
                    }
                    try Task.checkCancellation()

                    let processingElapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
                        - sourceReadyElapsedMs
                        - sourceReadElapsedMs
                    try capturedRead.validate()
                    let sidecarPublishStartedAt = Date()
                    let publishedSidecar = publishingCanonicalReaderSegmentSidecar(
                        processedPayload,
                        scheme: .ebook
                    )
                    let sidecarPublishElapsedMs = Int(
                        Date().timeIntervalSince(sidecarPublishStartedAt) * 1000
                    )
                    let processedResponseByteCount = processedPayload.combinedByteCount
                    let writingHint = ebookProcessedSectionWritingHint(from: url)
                    let responseBodyAttributes = [
                        "data-mnb-native-cache-outcome": cacheOutcome,
                        "data-mnb-native-cache-probe-outcome": cacheProbeOutcome,
                        "data-mnb-native-cache-probe-ms": "\(cacheProbeElapsedMs)",
                        "data-mnb-native-cache-reader-available": ebookProcessedTextCacheReader == nil ? "false" : "true",
                        "data-mnb-native-cache-writer-available": ebookProcessedTextCacheWriter == nil ? "false" : "true",
                        "data-mnb-native-content-fingerprint": processRequestKey.textFingerprint,
                        "data-mnb-native-did-coalesce": didCoalesce ? "true" : "false",
                        "data-mnb-native-processing-authoritative": processedPayload.isAuthoritativelyProcessed ? "true" : "false",
                        "data-mnb-native-response-bytes": "\(processedResponseByteCount)",
                        "data-mnb-native-source-bytes": "\(sourceData.count)",
                        "data-mnb-native-source-ready-ms": "\(sourceReadyElapsedMs)",
                        "data-mnb-native-source-read-ms": "\(sourceReadElapsedMs)",
                        "data-mnb-native-processing-ms": "\(processingElapsedMs)",
                        "data-mnb-native-document-bytes": "\(publishedSidecar.documentHTML.count)",
                        "data-mnb-native-sidecar-bytes": "\(publishedSidecar.canonicalSidecarByteCount)",
                        "data-mnb-native-sidecar-delivery": publishedSidecar.endpointURL == nil ? "embedded-or-empty" : "external",
                        "data-mnb-native-sidecar-publish-ms": "\(sidecarPublishElapsedMs)",
                    ]
                    let responseDecorationStartedAt = Date()
                    let decoratedDocumentHTML: Data
                    let paintDecorateStartedAt = Date()
                    if isDirectSectionLoad, publishedSidecar.canonicalSidecarByteCount > 0,
                       let ebookResponseTrackingStatusDecorator {
                        decoratedDocumentHTML = await EbookResponseTrackingContext.decorate(
                            payload: processedPayload,
                            contentURL: mainDocumentURL,
                            section: sectionHref,
                            presentation: sectionPresentation,
                            using: ebookResponseTrackingStatusDecorator
                        )
                    } else {
                        decoratedDocumentHTML = publishedSidecar.documentHTML
                    }
                    let paintDecorateElapsedMs = Int(Date().timeIntervalSince(paintDecorateStartedAt) * 1000)
                    try Task.checkCancellation()
                    var sectionHeadMarkup = publishedSidecar.headDescriptor ?? Data()
                    sectionHeadMarkup.append(ebookProcessedSectionMediaBootstrapMarkup())
                    let responseData = ebookHTMLDataWithInjectedResponseMetadata(
                        decoratedDocumentHTML,
                        baseURL: ebookProcessedSectionBaseURL(
                            sourceURL: mainDocumentURL,
                            sectionHref: sectionHref,
                            generationID: cachedSource.generationID,
                            packageSessionID: packageRead?.lease?.id
                        ),
                        writingHint: writingHint,
                        bodyAttributes: responseBodyAttributes,
                        presentation: sectionPresentation,
                        additionalHeadMarkup: sectionHeadMarkup,
                        readerStylesheet: EbookViewerAssetCache.shared.readerStylesheetAsset()?.data,
                        readerEbookScript: isDirectSectionLoad ? EbookViewerAssetCache.shared.readerEbookScriptAsset()?.data : nil,
                        readerVerticalWritingScript: isDirectSectionLoad ? EbookViewerAssetCache.shared.readerVerticalWritingScriptAsset()?.data : nil,
                        suppressesInitialPaginatorLayout: isDirectSectionLoad
                    )
                    let responseEncodeElapsedMs = Int(Date().timeIntervalSince(responseDecorationStartedAt) * 1000)
                    let responseReadyElapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
#if DEBUG
                    if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                        print("[COLD-PERF] scheme.section subpath=\(sectionHref) direct=\(isDirectSectionLoad) cache=\(cacheOutcome) srcReady=\(sourceReadyElapsedMs)ms srcRead=\(sourceReadElapsedMs)ms cacheProbe=\(cacheProbeElapsedMs)ms proc=\(processingElapsedMs)ms sidecar=\(sidecarPublishElapsedMs)ms paint=\(paintDecorateElapsedMs)ms encode=\(responseEncodeElapsedMs)ms total=\(responseReadyElapsedMs)ms srcBytes=\(sourceData.count) respBytes=\(responseData.count)")
                    }
#endif
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: [
                            "Cache-Control": "no-store",
                            "Content-Type": isDirectSectionLoad ? "text/html; charset=utf-8" : "text/plain; charset=utf-8",
                            "Content-Length": "\(responseData.count)",
                            "X-Manabi-Process-Cache": cacheOutcome,
                            "X-Manabi-Response-Ready-Elapsed-Ms": "\(responseReadyElapsedMs)",
                            "X-Manabi-Response-Encode-Elapsed-Ms": "\(responseEncodeElapsedMs)",
                            "X-Manabi-Did-Coalesce": didCoalesce ? "true" : "false",
                            "X-Manabi-Processing-Authoritative": processedPayload.isAuthoritativelyProcessed ? "true" : "false",
                            "X-Manabi-Sidecar-Delivery": publishedSidecar.endpointURL == nil ? "embedded-or-empty" : "external",
                            "X-Manabi-Sidecar-Bytes": "\(publishedSidecar.canonicalSidecarByteCount)",
                            "X-Manabi-Sidecar-Publish-Elapsed-Ms": "\(sidecarPublishElapsedMs)",
                        ]
                    ) ?? HTTPURLResponse(
                        url: url,
                        mimeType: nil,
                        expectedContentLength: responseData.count,
                        textEncodingName: "utf-8"
                    )
                    await { @MainActor in
                        self.finishActiveTask(
                            urlSchemeTask,
                            requiring: packageRead,
                            response: response,
                            data: responseData
                        )
                    }()
                    }
                    }
                } catch {
                    await { @MainActor in
                        self.failActiveTask(urlSchemeTask, error: error)
                    }()
                }
            } else if url.path == "/entries" {
                do {
#if DEBUG
                    let coldTraceEntries = ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
                    let tEntriesStart = coldTraceEntries ? CFAbsoluteTimeGetCurrent() : 0
#endif
                    guard let capturedRead = packageRead else { throw CustomSchemeHandlerError.fileNotFound }
                    let cachedSource = try await capturedRead.source(readerFileManager: readerFileManager)
                    let packageDocumentPath = packageRead?.lease?.package.fingerprint.packageDocumentPath
                    let preloadedTextEntries = Self.preloadedBootstrapTextEntries(
                        in: cachedSource,
                        packageDocumentPath: packageDocumentPath
                    )
                    let responseBody = EBookEntriesResponse(
                        entries: cachedSource.entries,
                        packageDocumentPath: packageDocumentPath,
                        preloadedTextEntries: preloadedTextEntries.isEmpty ? nil : preloadedTextEntries
                    )
                    let data = try JSONEncoder().encode(responseBody)
#if DEBUG
                    if coldTraceEntries {
                        let ms = Int(((CFAbsoluteTimeGetCurrent() - tEntriesStart) * 1000).rounded())
                        print("[COLD-PERF] scheme.entries count=\(cachedSource.entries.count) ms=\(ms)")
                    }
#endif
                    let response = ebookHTTPResponse(
                        url: url,
                        mimeType: "application/json",
                        byteCount: data.count,
                        textEncodingName: "utf-8"
                    )
                    await { @MainActor in
                        self.finishActiveTask(
                            urlSchemeTask,
                            requiring: packageRead,
                            response: response,
                            data: data
                        )
                    }()
                } catch {
                    await { @MainActor in
                        self.failActiveTask(urlSchemeTask, error: error)
                    }()
                }
            } else if url.path == "/entry" || url.path.hasPrefix("/entry-source/") || url.path.hasPrefix("/entry-session/") {
                let pathBackedRequest = ebookPathBackedEntryRequest(
                    from: url,
                    mainDocumentURL: request.mainDocumentURL
                )
                let queryBackedRequest: EbookPathBackedEntryRequest? = {
                    guard url.path == "/entry",
                          let capturedRead = packageRead,
                          let subpath = ebookEntryQuerySubpath(in: url) else { return nil }
                    return .init(sourceURL: capturedRead.sourceURL, generationID: nil,
                                 subpath: subpath, packageSessionID: capturedRead.lease?.id)
                }()
                guard let entryRequest = pathBackedRequest ?? queryBackedRequest else {
                    await { @MainActor in
                        self.failActiveTask(urlSchemeTask, error: CustomSchemeHandlerError.fileNotFound)
                    }()
                    return
                }

                do {
                    guard let capturedRead = packageRead else { throw CustomSchemeHandlerError.fileNotFound }
                    let cachedSource = try await capturedRead.source(readerFileManager: readerFileManager)
                    guard entryRequest.generationID.map({
                        cachedSource.generationID == $0
                    }) != false else {
                        throw ReaderPackageEntrySourceError.entryNotFound
                    }
                    // Path-backed native HTML/CSS bypasses Foliate Encryption.
                    // Query-backed /entry remains raw for its JS decoder.
                    let data: Data
                    if pathBackedRequest != nil {
                        data = try cachedSource.readNativeResource(subpath: entryRequest.subpath)
                    } else {
                        data = try cachedSource.readEntry(subpath: entryRequest.subpath)
                    }
                    let metadata = try cachedSource.mimeType(
                        subpath: entryRequest.subpath,
                        data: data,
                        nativeResource: pathBackedRequest != nil
                    )
                    let response = ebookHTTPResponse(
                        url: url,
                        mimeType: metadata.mimeType,
                        byteCount: data.count,
                        textEncodingName: metadata.textEncodingName,
                        additionalHeaderFields: ["Cache-Control": "no-store"]
                    )
                    await { @MainActor in
                        self.finishActiveTask(
                            urlSchemeTask,
                            requiring: packageRead,
                            response: response,
                            data: data
                        )
                    }()
                } catch {
                    if let sourceError = error as? ReaderPackageEntrySourceError,
                       case .entryNotFound = sourceError {
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 404,
                            httpVersion: nil,
                            headerFields: nil
                        )!
                        await { @MainActor in
                            self.finishActiveTask(
                                urlSchemeTask,
                                requiring: packageRead,
                                response: response
                            )
                        }()
                        return
                    }
                    await { @MainActor in
                        self.failActiveTask(urlSchemeTask, error: error)
                    }()
                }
            } else if url.pathComponents.starts(with: ["/", "load"]) {
                // Bundle file.
                if url.path.hasPrefix("/load/viewer-assets/") {
                    if let cachedAsset = try? EbookViewerAssetCache.shared.asset(forWebURL: url) {
                        guard !Task.isCancelled else { return }
                        let response = ebookHTTPResponse(
                            url: url,
                            mimeType: cachedAsset.mimeType,
                            byteCount: cachedAsset.data.count,
                            textEncodingName: cachedAsset.textEncodingName,
                            // Revisioned URLs (`?v=<sessionAssetToken>`) are safe for
                            // process-scoped WebKit MemoryCache reuse; unrevisioned URLs stay no-store.
                            additionalHeaderFields: ebookViewerAssetCacheHeaderFields(for: url)
                        )
                        await { @MainActor in
                            self.finishActiveTask(
                                urlSchemeTask,
                                requiring: packageRead,
                                response: response,
                                data: cachedAsset.data
                            )
                        }()
                    } else {
                        await { @MainActor in
                            self.failActiveTask(
                                urlSchemeTask,
                                error: CustomSchemeHandlerError.fileNotFound
                            )
                        }()
                    }
                } else if let viewerHtmlPath = EbookViewerAssetCache.viewerHTMLPath() {
                    // File viewer bundle file.
                        do {
                            let (response, data) = try await EBookLoadingActor().loadViewerFile(
                                at: viewerHtmlPath,
                                originalURL: url,
                                sharedFontCSSBase64: sharedFontCSSBase64,
                                sharedFontCSSBase64Provider: sharedFontCSSBase64Provider
                            )
                            try Task.checkCancellation()
                            await { @MainActor in
                                self.finishActiveTask(
                                    urlSchemeTask,
                                    requiring: packageRead,
                                    response: response,
                                    data: data
                                )
                            }()
                        } catch {
                            await { @MainActor in
                                self.failActiveTask(urlSchemeTask, error: error)
                            }()
                        }
                } else {
                    await { @MainActor in
                        self.failActiveTask(
                            urlSchemeTask,
                            error: CustomSchemeHandlerError.fileNotFound
                        )
                    }()
                }
            } else {
                await { @MainActor in
                    self.failActiveTask(
                        urlSchemeTask,
                        error: CustomSchemeHandlerError.fileNotFound
                    )
                }()
            }
        }
        schemeTaskCompletionOwnership.attachCancellation(
            urlSchemeTask as AnyObject,
            cancellation: { workTask.cancel() }
        )
    }
    
    nonisolated internal static func bundleURLFromWebURL(_ url: URL) -> URL? {
        EbookViewerAssetCache.bundleURLFromWebURL(url)
    }

    private func runSectionProcessing(
        key: EBookSectionProcessingRequestKey,
        mainDocumentURL: URL,
        sectionHref: String,
        sourceText: String,
        isSpeculative: Bool,
        isDirectSectionLoad: Bool = false,
        capturedRead: EbookCapturedPackageRead,
        ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter?,
        ebookForegroundSectionGate: EbookForegroundSectionGate?,
        ebookTextProcessor: @escaping EbookTextProcessor,
        processReadabilityContent: EbookReadabilityContentProcessor?,
        processHTMLDocument: EbookHTMLDocumentProcessor?,
        processHTMLBytes: EbookHTMLBytesProcessor?,
        processHTML: EbookHTMLProcessor?
    ) async throws -> (payload: EbookProcessedSectionPayload, didCoalesce: Bool) {
        try await processSectionForRequest(
            key: key,
            isSpeculative: isSpeculative
        ) {
            let runProcessing: @Sendable () async throws -> EbookProcessedSectionPayload = {
                let processingActor = EBookProcessingActor(
                    ebookProcessedTextCacheWriter: ebookProcessedTextCacheWriter.map { writer in
                        { contentURL, location, fingerprint, payload in
                            do { try capturedRead.validate() } catch { return }
                            await writer(contentURL, location, fingerprint, payload)
                        }
                    },
                    ebookTextProcessor: ebookTextProcessor,
                    processReadabilityContent: processReadabilityContent,
                    processHTMLDocument: processHTMLDocument,
                    processHTMLBytes: processHTMLBytes,
                    processHTML: processHTML
                )
                return try await EbookResponseTrackingContext.$directSectionLocation.withValue(
                    isDirectSectionLoad ? sectionHref : nil
                ) {
                    try await processingActor.process(
                        contentURL: mainDocumentURL,
                        location: sectionHref,
                        text: sourceText,
                        contentFingerprint: key.textFingerprint,
                        isCacheWarmer: false
                    )
                }
            }
            if let ebookForegroundSectionGate {
                return try await ebookForegroundSectionGate(runProcessing)
            }
            return try await runProcessing()
        }
    }

    private func capturePackageRead(
        _ request: URLRequest,
        readerFileManager: ReaderFileManager
    ) throws -> EbookCapturedPackageRead? {
        guard let url = request.url else { throw CustomSchemeHandlerError.fileNotFound }
        let sourceURL: URL
        let generationID: String?
        let sessionID: String?
        let suppliedID = try ebookPackageSessionID(in: url,
            header: request.value(forHTTPHeaderField: "X-Ebook-Package-Session"))
        switch url.path {
        case "/processed-section":
            guard let parsed = ebookDirectSectionRequest(from: url) else { throw CustomSchemeHandlerError.fileNotFound }
            // The document's URL must retain the capability for relative asset
            // ownership; accepting only a header here would lose that context.
            guard parsed.packageSessionID == suppliedID,
                  ebookPackageSourceURL(requestURL: url, mainDocumentURL: request.mainDocumentURL,
                    header: request.value(forHTTPHeaderField: "X-Ebook-Source-URL"))
                    == parsed.sourceURL else { throw CustomSchemeHandlerError.fileNotFound }
            sourceURL = parsed.sourceURL; sessionID = suppliedID; generationID = nil
        case "/entries", "/entry":
            guard let source = ebookPackageSourceURL(requestURL: url, mainDocumentURL: request.mainDocumentURL,
                header: request.value(forHTTPHeaderField: "X-Ebook-Source-URL")) else {
                throw CustomSchemeHandlerError.fileNotFound
            }
            sourceURL = source; sessionID = suppliedID; generationID = nil
        default:
            guard url.path.hasPrefix("/entry-source/") || url.path.hasPrefix("/entry-session/") else { return nil }
            guard let parsed = ebookPathBackedEntryRequest(from: url, mainDocumentURL: request.mainDocumentURL),
                  suppliedID == nil || suppliedID == parsed.packageSessionID,
                  ebookPackageSourceURL(requestURL: url, mainDocumentURL: request.mainDocumentURL,
                    header: request.value(forHTTPHeaderField: "X-Ebook-Source-URL"))
                    == parsed.sourceURL else {
                throw CustomSchemeHandlerError.fileNotFound
            }
            sourceURL = parsed.sourceURL; sessionID = parsed.packageSessionID; generationID = parsed.generationID
        }
        if let documentURL = request.mainDocumentURL, documentURL.path == "/processed-section" {
            guard let owner = ebookDirectSectionRequest(from: documentURL),
                  owner.packageSessionID == sessionID else {
                throw CustomSchemeHandlerError.fileNotFound
            }
        }
        // Bound sessions authorize their immutable snapshot even after the
        // physical path disappears. Legacy requests retain file-manager and
        // main-document authorization before any asynchronous source lookup.
        if sessionID == nil {
            guard ebookAuthorizedMainDocumentURL(for: request, readerFileManager: readerFileManager)
                    == sourceURL else { throw CustomSchemeHandlerError.fileNotFound }
        }
        return .init(access: try packageSessionBinding.capture(
            sourceURL: sourceURL, sessionID: sessionID, generationID: generationID))
    }

    private func setActivePackageURL(_ url: URL) {
        activePackageURLLock.lock()
        activePackageURL = url
        activePackageURLLock.unlock()
    }

    private func validatedMainDocumentURL(
        for request: URLRequest,
        readerFileManager: ReaderFileManager
    ) -> URL? {
        activePackageURLLock.lock()
        let currentActivePackageURL = activePackageURL
        activePackageURLLock.unlock()
        return ebookAuthorizedMainDocumentURL(
            for: request,
            activePackageURL: currentActivePackageURL,
            readerFileManager: readerFileManager
        )
    }
    
    nonisolated private static func mimeType(ofFileAtUrl url: URL) -> String? {
        return UTType(filenameExtension: url.lakePathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// Speculatively starts processing the initial EPUB spine section right after
    /// `restore` completes (before `loadViewerScript` + JS `reader.open` + iframe
    /// mount) through the exact same `sectionProcessingDeduper` used by WebKit's
    /// `/processed-section` handler. When WebKit's request arrives ~350ms later,
    /// it coalesces onto the already-running operation (`final-miss-coalesced`) or
    /// hits the cache directly (`final-direct-hit`).
    @MainActor
    func startInitialSectionPrewarm(
        loaderURL: URL,
        packageSessionID: String,
        initialRestore: ReaderContentEbookInitialRestore?
    ) -> Task<Void, Never>? {
        guard let ebookTextProcessor = self.ebookTextProcessor,
              let readerFileManager = self.readerFileManager else {
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                print("[COLD-PERF] prewarm.initialSection.skip reason=missingDeps proc=\(self.ebookTextProcessor != nil) fm=\(self.readerFileManager != nil)")
            }
#endif
            return nil
        }
        let capturedRead: EbookCapturedPackageRead
        do {
            capturedRead = EbookCapturedPackageRead(
                access: try packageSessionBinding.capture(
                    sourceURL: loaderURL,
                    sessionID: packageSessionID,
                    generationID: nil
                )
            )
        } catch {
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                print("[COLD-PERF] prewarm.initialSection.skip reason=captureError err=\(error)")
            }
#endif
            return nil
        }
        let ebookProcessingVariantProvider = self.ebookProcessingVariantProvider
        let ebookProcessedTextCacheReader = self.ebookProcessedTextCacheReader
        let ebookProcessedTextCacheWriter = self.ebookProcessedTextCacheWriter
        let ebookForegroundSectionGate = self.ebookForegroundSectionGate
        let processReadabilityContent = self.processReadabilityContent
        let processHTMLDocument = self.processHTMLDocument
        let processHTMLBytes = self.processHTMLBytes
        let processHTML = self.processHTML
        return Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                async let processingVariantTask = ebookProcessingVariantProvider?()
                async let cachedSourceTask = capturedRead.source(readerFileManager: readerFileManager)
                let processingVariant = await processingVariantTask
                let cachedSource = try await cachedSourceTask
                try Task.checkCancellation()
                guard let packageDocumentPath = capturedRead.lease?.package.fingerprint.packageDocumentPath,
                      let sectionHref = EbookOPFSpineResolver.resolveInitialSectionSubpath(
                        readEntry: { subpath in
                            if let preloaded = capturedRead.lease?.package.preloadedBootstrapText(for: subpath) {
                                return Data(preloaded.utf8)
                            }
                            return try cachedSource.readEntry(subpath: subpath)
                        },
                        packageDocumentPath: packageDocumentPath,
                        initialRestore: initialRestore
                      ) else {
#if DEBUG
                    if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                        let opfStr = capturedRead.lease?.package.fingerprint.packageDocumentPath ?? "nil"
                        let cfiStr = initialRestore?.cfi ?? "nil"
                        let fracStr = initialRestore?.fractionalCompletion.map { "\($0)" } ?? "nil"
                        print("[COLD-PERF] prewarm.initialSection.skip reason=noSectionHref opf=\(opfStr) cfi=\(cfiStr) frac=\(fracStr)")
                    }
#endif
                    return
                }
                let processingSource = capturedRead.lease.map { lease in
                    EbookPackageProcessingSource(lease: lease) {
                        try capturedRead.validate()
                    }
                }
                let mainDocumentURL = capturedRead.sourceURL
                try await EbookPackageProcessingContext.$source.withValue(processingSource) {
                    try await EbookProcessingVariantContext.$current.withValue(processingVariant) {
                        try Task.checkCancellation()
                        let sourceData = try cachedSource.readEntry(subpath: sectionHref)
                        try Task.checkCancellation()
                        let processRequestKey = EBookSectionProcessingRequestKey(
                            contentURL: mainDocumentURL,
                            location: sectionHref,
                            contentData: sourceData,
                            processingVariant: processingVariant ?? .unspecified,
                            packageSessionID: capturedRead.lease?.id
                        )
                        let cacheProbe = try await probeEbookProcessedSectionCache(
                            reader: ebookProcessedTextCacheReader,
                            contentURL: mainDocumentURL,
                            location: sectionHref,
                            contentFingerprint: processRequestKey.textFingerprint
                        )
                        guard cacheProbe.payload == nil else { return }
#if DEBUG
                        if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                            print("[COLD-PERF] prewarm.initialSection.start subpath=\(sectionHref) bytes=\(sourceData.count)")
                        }
#endif
                        let sourceText = ReaderPackageEntrySource.decodeText(sourceData)
                        _ = try await self.runSectionProcessing(
                            key: processRequestKey,
                            mainDocumentURL: mainDocumentURL,
                            sectionHref: sectionHref,
                            sourceText: sourceText,
                            isSpeculative: true,
                            capturedRead: capturedRead,
                            ebookProcessedTextCacheWriter: ebookProcessedTextCacheWriter,
                            ebookForegroundSectionGate: ebookForegroundSectionGate,
                            ebookTextProcessor: ebookTextProcessor,
                            processReadabilityContent: processReadabilityContent,
                            processHTMLDocument: processHTMLDocument,
                            processHTMLBytes: processHTMLBytes,
                            processHTML: processHTML
                        )
                    }
                }
            } catch {
#if DEBUG
                if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                    print("[COLD-PERF] prewarm.initialSection.err \(error)")
                }
#endif
                // Speculative prewarm errors/cancellations are non-fatal; WebKit's
                // real `/processed-section` request remains authoritative.
            }
        }
    }

    /// Supplies `window.loadEBook(...)` with package entries, verified bootstrap
    /// XML, and bounded reads of the initial section and its stylesheets.
    @MainActor
    func nativeBootstrapPayload(
        loaderURL: URL,
        packageSessionID: String,
        initialRestore: ReaderContentEbookInitialRestore? = nil
    ) async -> [String: any Sendable]? {
        guard self.readerFileManager != nil else { return nil }
        let capturedRead: EbookCapturedPackageRead
        do {
            capturedRead = EbookCapturedPackageRead(
                access: try packageSessionBinding.capture(
                    sourceURL: loaderURL,
                    sessionID: packageSessionID,
                    generationID: nil
                )
            )
        } catch {
            return nil
        }
        guard let lease = capturedRead.lease,
              (try? capturedRead.validate()) != nil else {
            return nil
        }
        let packageDocumentPath = lease.package.fingerprint.packageDocumentPath
        guard !packageDocumentPath.isEmpty else {
            return nil
        }
        let entries: [[String: any Sendable]] = lease.package.entries.map {
            ["path": $0.path, "size": $0.size]
        }
        let preload = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled, (try? capturedRead.validate()) != nil else {
                return (
                    preloadedTexts: lease.package.preloadedBootstrapTexts,
                    writingDirections: [String: [String: String]]()
                )
            }
            return Self.preloadInitialSectionBootstrap(
                in: lease,
                packageDocumentPath: packageDocumentPath,
                initialRestore: initialRestore
            )
        }
        let preloaded = await withTaskCancellationHandler {
            await preload.value
        } onCancel: {
            preload.cancel()
        }
        guard !Task.isCancelled, (try? capturedRead.validate()) != nil else {
            return nil
        }
        var payload: [String: any Sendable] = [
            "entries": entries,
            "packageDocumentPath": packageDocumentPath,
            "preloadedTexts": preloaded.preloadedTexts,
        ]
        if !preloaded.writingDirections.isEmpty {
            payload["initialSectionWritingDirections"] = preloaded.writingDirections
        }
        return payload
    }

    nonisolated private static let writingDirectionHTMLCommentRegex = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->"#
    )
    nonisolated private static let writingDirectionCSSCommentRegex = try! NSRegularExpression(
        pattern: #"/\*[\s\S]*?\*/"#
    )
    nonisolated private static let writingDirectionCSSRuleRegex = try! NSRegularExpression(
        pattern: #"([^{}@;]+)\{([^{}]*)\}"#
    )
    nonisolated private static let writingDirectionDeclRegex = try! NSRegularExpression(
        pattern: #"(?:^|;)\s*(?:-webkit-)?writing-mode\s*:\s*([^;]+)"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let writingDirectionSimpleSelectorRegex = try! NSRegularExpression(
        pattern: #"^(?:(html|body|:root))?(?:\.([a-zA-Z0-9_-]+))*$"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let writingDirectionClassTokenRegex = try! NSRegularExpression(
        pattern: #"\.([a-zA-Z0-9_-]+)"#
    )
    nonisolated private static let writingDirectionRootBodyRegex = try! NSRegularExpression(
        pattern: #"(?:html|body|:root)"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let writingDirectionAtRuleOrImportantRegex = try! NSRegularExpression(
        pattern: #"@(?:media|supports|layer|container|import)\b|!important"#,
        options: [.caseInsensitive]
    )

    nonisolated private static func strippingHTMLComments(_ html: String) -> String {
        guard html.contains("<!--") else { return html }
        let range = NSRange(html.startIndex..., in: html)
        return writingDirectionHTMLCommentRegex.stringByReplacingMatches(
            in: html,
            range: range,
            withTemplate: ""
        )
    }

    nonisolated private static func hasExternalOrBodyStylesheetLink(in commentStrippedHTML: String) -> Bool {
        let headCloseLowerBound = commentStrippedHTML
            .range(of: "</head>", options: [.caseInsensitive])?.lowerBound
        var cursor = commentStrippedHTML.startIndex
        while let tagStart = commentStrippedHTML.range(
            of: "<link",
            options: [.caseInsensitive],
            range: cursor..<commentStrippedHTML.endIndex
        ) {
            let afterName = tagStart.upperBound
            guard afterName < commentStrippedHTML.endIndex else { break }
            let nextChar = commentStrippedHTML[afterName]
            guard nextChar.isWhitespace || nextChar == ">" || nextChar == "/" else {
                cursor = afterName
                continue
            }
            guard let tagEnd = commentStrippedHTML[afterName...].firstIndex(of: ">") else { return true }
            let attrSlice = commentStrippedHTML[afterName..<tagEnd]
            cursor = commentStrippedHTML.index(after: tagEnd)
            let attrs = parseSimpleHTMLAttributes(attrSlice)
            guard let rel = attrs["rel"] else { continue }
            let relTokens = rel.lowercased().split(whereSeparator: { $0.isWhitespace })
            guard relTokens.contains("stylesheet"), !relTokens.contains("alternate") else { continue }
            if let headCloseLowerBound, tagStart.lowerBound >= headCloseLowerBound {
                return true
            }
            let rawHref = attrs["href"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if rawHref.isEmpty || rawHref.hasPrefix("//") {
                return true
            }
            let lowerHref = rawHref.lowercased()
            if lowerHref.hasPrefix("http:")
                || lowerHref.hasPrefix("https:")
                || lowerHref.hasPrefix("data:")
                || lowerHref.hasPrefix("blob:") {
                return true
            }
        }
        return false
    }

    // The direction probe must see every stylesheet in the prefix it inspects.
    nonisolated private static let writingDirectionScanLimit = 65_536

    nonisolated static func extractLinkedStylesheetHrefs(
        fromSectionHTML html: String,
        maxCount: Int = 4
    ) -> [String] {
        guard maxCount > 0 else { return [] }
        let scanSlice = strippingHTMLComments(String(decoding: html.utf8.prefix(writingDirectionScanLimit), as: UTF8.self))
        let headSlice: Substring
        if let headCloseRange = scanSlice.range(of: "</head>", options: [.caseInsensitive]) {
            headSlice = scanSlice[..<headCloseRange.lowerBound]
        } else {
            headSlice = scanSlice[...]
        }
        var hrefs = [String]()
        hrefs.reserveCapacity(min(maxCount, 4))
        var cursor = headSlice.startIndex
        while hrefs.count < maxCount,
              let tagStart = headSlice.range(of: "<link", options: [.caseInsensitive], range: cursor..<headSlice.endIndex) {
            let afterName = tagStart.upperBound
            guard afterName < headSlice.endIndex else { break }
            let nextChar = headSlice[afterName]
            guard nextChar.isWhitespace || nextChar == ">" || nextChar == "/" else {
                cursor = afterName
                continue
            }
            guard let tagEnd = headSlice[afterName...].firstIndex(of: ">") else { break }
            let attrSlice = headSlice[afterName..<tagEnd]
            cursor = headSlice.index(after: tagEnd)
            let attrs = parseSimpleHTMLAttributes(attrSlice)
            guard let rel = attrs["rel"] else { continue }
            let relTokens = rel.lowercased().split(whereSeparator: { $0.isWhitespace })
            guard relTokens.contains("stylesheet"), !relTokens.contains("alternate") else { continue }
            guard let rawHref = attrs["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawHref.isEmpty,
                  !rawHref.hasPrefix("#"),
                  !rawHref.hasPrefix("//") else {
                continue
            }
            let lowerHref = rawHref.lowercased()
            if lowerHref.hasPrefix("http:") || lowerHref.hasPrefix("https:") || lowerHref.hasPrefix("data:") {
                continue
            }
            let cleanedHref = rawHref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedHref.isEmpty {
                hrefs.append(cleanedHref)
            }
        }
        return hrefs
    }

    nonisolated private static func parseSimpleHTMLAttributes(_ slice: Substring) -> [String: String] {
        var result = [String: String]()
        var i = slice.startIndex
        let end = slice.endIndex
        while i < end {
            while i < end && slice[i].isWhitespace { i = slice.index(after: i) }
            guard i < end, slice[i] != "/" else { break }
            let nameStart = i
            while i < end && !slice[i].isWhitespace && slice[i] != "=" && slice[i] != "/" {
                i = slice.index(after: i)
            }
            let name = slice[nameStart..<i].lowercased()
            guard !name.isEmpty else { break }
            while i < end && slice[i].isWhitespace { i = slice.index(after: i) }
            guard i < end && slice[i] == "=" else {
                result[name] = ""
                continue
            }
            i = slice.index(after: i)
            while i < end && slice[i].isWhitespace { i = slice.index(after: i) }
            guard i < end else { break }
            let value: String
            let quote = slice[i]
            if quote == "\"" || quote == "'" {
                i = slice.index(after: i)
                let valStart = i
                while i < end && slice[i] != quote { i = slice.index(after: i) }
                value = String(slice[valStart..<i])
                if i < end { i = slice.index(after: i) }
            } else {
                let valStart = i
                while i < end && !slice[i].isWhitespace {
                    if slice[i] == "/" && slice.index(after: i) == end {
                        break
                    }
                    i = slice.index(after: i)
                }
                value = String(slice[valStart..<i])
            }
            if result[name] == nil {
                result[name] = value
            }
        }
        return result
    }

    /// Resolves the initial section's writing direction natively when unambiguous
    /// so `window.loadEBook(...)` can skip serializing large raw HTML/CSS strings
    /// over the WebKit bridge and skip JS `DOMParser` probing. Falls back cleanly
    /// to including `preloadedTexts` whenever rules are ambiguous.
    nonisolated static func detectInitialSectionWritingDirection(
        html: String,
        subpath: String,
        cssHrefs: [String],
        loadCSS: (String) -> String?
    ) -> (direction: String, writingMode: String)? {
        let scanSlice = strippingHTMLComments(String(decoding: html.utf8.prefix(writingDirectionScanLimit), as: UTF8.self))
        if html.utf8.count > writingDirectionScanLimit {
            guard let body = scanSlice.range(of: "<body", options: [.caseInsensitive]),
                  scanSlice[body.upperBound...].contains(">") else { return nil }
            // The JS probe also considers styles and links in the body. Include
            // enough overlap to catch a tag straddling the prefix boundary.
            let tail = String(decoding: html.utf8.dropFirst(writingDirectionScanLimit - 6), as: UTF8.self)
            if tail.range(of: "<style", options: [.caseInsensitive]) != nil
                || tail.range(of: "<link", options: [.caseInsensitive]) != nil {
                return nil
            }
        }
        func extractTagAttributes(named tagName: String) -> [String: String] {
            var cursor = scanSlice.startIndex
            while let start = scanSlice.range(of: "<\(tagName)", options: [.caseInsensitive], range: cursor..<scanSlice.endIndex) {
                let afterName = start.upperBound
                guard afterName < scanSlice.endIndex else { break }
                let ch = scanSlice[afterName]
                guard ch.isWhitespace || ch == ">" || ch == "/" else {
                    cursor = afterName
                    continue
                }
                guard let end = scanSlice[afterName...].firstIndex(of: ">") else { break }
                return parseSimpleHTMLAttributes(scanSlice[afterName..<end])
            }
            return [:]
        }
        func inlineWritingMode(from style: String?) -> String? {
            guard let style, !style.isEmpty else { return nil }
            guard let match = Self.writingDirectionDeclRegex.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)),
                  let range = Range(match.range(at: 1), in: style) else {
                return nil
            }
            let mode = style[range].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (mode == "vertical-rl" || mode == "vertical-lr" || mode == "horizontal-tb") ? mode : nil
        }
        let htmlAttrs = extractTagAttributes(named: "html")
        let bodyAttrs = extractTagAttributes(named: "body")
        if let mode = inlineWritingMode(from: bodyAttrs["style"]) ?? inlineWritingMode(from: htmlAttrs["style"]) {
            if mode == "vertical-rl" || mode == "vertical-lr" {
                return ("vertical", mode)
            }
            return ("horizontal", "horizontal-tb")
        }
        let rootClasses = (htmlAttrs["class"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let bodyClasses = (bodyAttrs["class"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let rootClassSet = Set(rootClasses)
        let bodyClassSet = Set(bodyClasses)
        let explicitDataDir = bodyAttrs["data-mnb-writing-direction"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Any inline <style> mentioning writing-mode or @import defers to JS probe.
        let lowerScan = scanSlice.lowercased()
        var cursor = lowerScan.startIndex
        while let styleStart = lowerScan.range(of: "<style", range: cursor..<lowerScan.endIndex) {
            let afterName = styleStart.upperBound
            guard afterName < lowerScan.endIndex else { break }
            let nextCh = lowerScan[afterName]
            guard nextCh.isWhitespace || nextCh == ">" else {
                cursor = afterName
                continue
            }
            guard let openEnd = lowerScan[afterName...].firstIndex(of: ">") else { return nil }
            let contentStart = lowerScan.index(after: openEnd)
            guard let closeStart = lowerScan.range(of: "</style", range: contentStart..<lowerScan.endIndex) else {
                return nil
            }
            let styleBody = lowerScan[contentStart..<closeStart.lowerBound]
            if styleBody.contains("writing-mode") || styleBody.contains("@import") {
                return nil
            }
            cursor = closeStart.upperBound
        }

        if rootClassSet.contains("vltr") { return ("vertical", "vertical-lr") }
        if explicitDataDir == "vertical" || rootClassSet.contains("vrtl") || bodyClassSet.contains("reader-vertical-writing") {
            return ("vertical", "vertical-rl")
        }
        if explicitDataDir == "horizontal" || rootClassSet.contains("hltr") || rootClassSet.contains("hrtl") {
            return ("horizontal", "horizontal-tb")
        }

        if hasExternalOrBodyStylesheetLink(in: scanSlice) {
            return nil
        }

        if cssHrefs.isEmpty {
            return !bodyClasses.isEmpty ? ("horizontal", "horizontal-tb") : nil
        }

        // Load linked stylesheets conservatively (mirrors ebook-viewer.js fast path).
        var collectedCSS = [String]()
        var hasWritingModeDecl = false
        for href in cssHrefs {
            let resolved = resolveOPFRelativeHref(href, relativeTo: subpath)
            guard !resolved.isEmpty, let cssText = loadCSS(resolved) else {
                return nil
            }
            let lowerCSS = cssText.lowercased()
            if lowerCSS.contains("@import") {
                return nil
            }
            if lowerCSS.contains("writing-mode") {
                hasWritingModeDecl = true
            }
            collectedCSS.append(cssText)
        }

        if !hasWritingModeDecl {
            return !bodyClasses.isEmpty ? ("horizontal", "horizontal-tb") : nil
        }

        var matchedModes = Set<String>()
        for rawCSS in collectedCSS {
            let fullRange = NSRange(rawCSS.startIndex..., in: rawCSS)
            let stripped = Self.writingDirectionCSSCommentRegex.stringByReplacingMatches(in: rawCSS, range: fullRange, withTemplate: "")
            let lowerStripped = stripped.lowercased()
            guard lowerStripped.contains("writing-mode") else { continue }
            let strippedRange = NSRange(stripped.startIndex..., in: stripped)
            if Self.writingDirectionAtRuleOrImportantRegex.firstMatch(in: stripped, range: strippedRange) != nil {
                return nil
            }
            let rules = Self.writingDirectionCSSRuleRegex.matches(in: stripped, range: strippedRange)
            guard !rules.isEmpty else { return nil }
            for rule in rules {
                guard let selRange = Range(rule.range(at: 1), in: stripped),
                      let declRange = Range(rule.range(at: 2), in: stripped) else {
                    return nil
                }
                let decls = String(stripped[declRange])
                guard decls.lowercased().contains("writing-mode") else { continue }
                let wmMatches = Self.writingDirectionDeclRegex.matches(in: decls, range: NSRange(decls.startIndex..., in: decls))
                var ruleMode: String?
                for wmMatch in wmMatches {
                    guard let valRange = Range(wmMatch.range(at: 1), in: decls) else { return nil }
                    let val = decls[valRange].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard val == "vertical-rl" || val == "vertical-lr" || val == "horizontal-tb" else {
                        return nil
                    }
                    ruleMode = val
                }
                guard let ruleMode else { return nil }
                for rawSel in stripped[selRange].split(separator: ",") {
                    let sel = rawSel.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sel.isEmpty else { continue }
                    let selNSRange = NSRange(sel.startIndex..., in: sel)
                    guard let sm = Self.writingDirectionSimpleSelectorRegex.firstMatch(in: sel, range: selNSRange) else {
                        if Self.writingDirectionRootBodyRegex.firstMatch(in: sel, range: selNSRange) != nil {
                            return nil
                        }
                        continue
                    }
                    let tagPart: String?
                    if let tr = Range(sm.range(at: 1), in: sel) {
                        tagPart = sel[tr].lowercased()
                    } else {
                        tagPart = nil
                    }
                    let classes = Self.writingDirectionClassTokenRegex.matches(in: sel, range: selNSRange).compactMap { m -> String? in
                        Range(m.range(at: 1), in: sel).map { String(sel[$0]) }
                    }
                    let matchesRoot = (tagPart == nil || tagPart == "html" || tagPart == ":root")
                        && (tagPart != nil || !classes.isEmpty)
                        && classes.allSatisfy { rootClassSet.contains($0) }
                    let matchesBody = (tagPart == nil || tagPart == "body")
                        && (tagPart != nil || !classes.isEmpty)
                        && classes.allSatisfy { bodyClassSet.contains($0) }
                    if matchesRoot || matchesBody {
                        matchedModes.insert(ruleMode)
                    }
                }
            }
        }
        guard matchedModes.count == 1, let mode = matchedModes.first else {
            return nil
        }
        if mode == "vertical-rl" || mode == "vertical-lr" {
            return ("vertical", mode)
        }
        if mode == "horizontal-tb", rootClassSet.contains("hltr") || !bodyClasses.isEmpty {
            return ("horizontal", "horizontal-tb")
        }
        return nil
    }

    nonisolated private static func preloadInitialSectionBootstrap(
        in lease: ReaderEBookServingLease,
        packageDocumentPath: String,
        initialRestore: ReaderContentEbookInitialRestore?
    ) -> (preloadedTexts: [String: String], writingDirections: [String: [String: String]]) {
        var merged = lease.package.preloadedBootstrapTexts
        let maxSectionBytes = 262_144
        let maxStylesheetBytes = 131_072
        guard let sectionSubpath = EbookOPFSpineResolver.resolveInitialSectionSubpath(
            readEntry: { subpath in
                if let preloaded = lease.package.preloadedBootstrapText(for: subpath) {
                    return Data(preloaded.utf8)
                }
                return try lease.readCachedEntry(subpath: subpath)
            },
            packageDocumentPath: packageDocumentPath,
            initialRestore: initialRestore
        ) else {
            return (merged, [:])
        }
        var loadedExtra = [String: String]()
        func loadUTF8Entry(subpath: String, maxBytes: Int) -> String? {
            // Check exact archive membership before consulting the string-keyed
            // viewer payload. Swift treats distinct Unicode spellings as equal.
            guard !Task.isCancelled,
                  let knownSize = lease.package.entrySize(subpath: subpath),
                  knownSize >= 0, knownSize <= maxBytes else { return nil }
            if let existing = merged[subpath] ?? loadedExtra[subpath] {
                return existing
            }
            guard let data = try? lease.readCachedEntry(subpath: subpath, maxCachedBytes: maxBytes),
                  data.count == knownSize else {
                return nil
            }
            if let metadata = try? lease.metadata(subpath: subpath, data: data),
               let encodingName = metadata.textEncodingName?.lowercased(),
               encodingName != "utf-8" && encodingName != "utf8" {
                return nil
            }
            let payload: Data
            if data.count >= 3
                && data[data.startIndex] == 0xEF
                && data[data.index(after: data.startIndex)] == 0xBB
                && data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
                payload = data.dropFirst(3)
            } else {
                payload = data
            }
            guard let text = String(data: payload, encoding: .utf8) else {
                return nil
            }
            loadedExtra[subpath] = text
            return text
        }
        guard let sectionHTML = loadUTF8Entry(subpath: sectionSubpath, maxBytes: maxSectionBytes) else {
            return (merged, [:])
        }
        let rawCSSHrefs = extractLinkedStylesheetHrefs(fromSectionHTML: sectionHTML, maxCount: 5)
        let cssHrefs = Array(rawCSSHrefs.prefix(4))
        if rawCSSHrefs.count <= 4,
           let resolvedDirection = detectInitialSectionWritingDirection(
            html: sectionHTML,
            subpath: sectionSubpath,
            cssHrefs: cssHrefs,
            loadCSS: { loadUTF8Entry(subpath: $0, maxBytes: maxStylesheetBytes) }
           ) {
            // Unambiguous native resolution: omit raw HTML/CSS strings from IPC!
            return (
                merged,
                [sectionSubpath: ["direction": resolvedDirection.direction, "writingMode": resolvedDirection.writingMode]]
            )
        }
        for href in cssHrefs {
            guard !Task.isCancelled else { break }
            let resolvedCSS = resolveOPFRelativeHref(href, relativeTo: sectionSubpath)
            guard !resolvedCSS.isEmpty else { continue }
            _ = loadUTF8Entry(subpath: resolvedCSS, maxBytes: maxStylesheetBytes)
        }
        for (key, value) in loadedExtra where merged[key] == nil {
            merged[key] = value
        }
        return (merged, [:])
    }

    nonisolated static func parseSpineIndex(fromEPUBCFI cfi: String) -> Int? {
        EbookOPFSpineResolver.parseSpineIndex(fromEPUBCFI: cfi)
    }

    nonisolated static func parseOPFManifestAndSpine(
        _ opf: String
    ) -> (manifestHrefByID: [String: String], spineItems: [(idref: String, isLinear: Bool)])? {
        EbookOPFSpineResolver.parseOPFManifestAndSpine(opf)
    }

    nonisolated static func resolveOPFRelativeHref(
        _ rawHref: String,
        relativeTo packageDocumentPath: String
    ) -> String {
        EbookOPFSpineResolver.resolveOPFRelativeHref(
            rawHref,
            relativeTo: packageDocumentPath
        )
    }

    /// Reads small bootstrap XML files so `/entries` can eliminate separate `/entry`
    /// IPC round-trips on cold open.
    nonisolated private static func preloadedBootstrapTextEntries(
        in source: EbookResolvedPackageSource,
        packageDocumentPath: String?
    ) -> [String: String] {
        let maxPreloadedEntryBytes = 262_144
        var preloaded = [String: String]()
        preloaded.reserveCapacity(4)
        func preloadIfEligible(_ subpath: String) -> String? {
            guard !Task.isCancelled, let knownSize = source.entrySize(subpath: subpath),
                  knownSize >= 0,
                  knownSize <= maxPreloadedEntryBytes,
                  let data = try? source.readEntry(subpath: subpath),
                  data.count == knownSize else {
                return nil
            }
            guard let metadata = try? source.mimeType(subpath: subpath, data: data) else { return nil }
            if let encodingName = metadata.textEncodingName?.lowercased(),
               encodingName != "utf-8" && encodingName != "utf8" {
                return nil
            }
            let payload: Data
            if data.count >= 3
                && data[data.startIndex] == 0xEF
                && data[data.index(after: data.startIndex)] == 0xBB
                && data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
                payload = data.dropFirst(3)
            } else {
                payload = data
            }
            guard let text = String(data: payload, encoding: .utf8) else {
                return nil
            }
            // Swift String keys can compare equal for byte-distinct ZIP paths.
            // Never return the second document under the first one's spelling.
            guard preloaded[subpath] == nil else { return nil }
            preloaded[subpath] = text
            return text
        }
        _ = preloadIfEligible("META-INF/container.xml")
        _ = preloadIfEligible("META-INF/encryption.xml")
        if let packageDocumentPath,
           !packageDocumentPath.isEmpty,
           let opfText = preloadIfEligible(packageDocumentPath) {
            let (navHref, ncxHref) = parseOPFNavigationDocumentHrefs(opfText)
            var preloadedNav = false
            if let navHref, !navHref.isEmpty {
                let resolvedNav = resolveOPFRelativeHref(navHref, relativeTo: packageDocumentPath)
                if !resolvedNav.isEmpty, preloadIfEligible(resolvedNav) != nil {
                    preloadedNav = true
                }
            }
            if !preloadedNav, let ncxHref, !ncxHref.isEmpty {
                let resolvedNCX = resolveOPFRelativeHref(ncxHref, relativeTo: packageDocumentPath)
                if !resolvedNCX.isEmpty {
                    _ = preloadIfEligible(resolvedNCX)
                }
            }
        }
        return preloaded
    }

    // This is an optional optimization. If the package is malformed or
    // contains a DTD, leave discovery to the existing viewer loader.
    nonisolated static func parseOPFNavigationDocumentHrefs(
        _ opf: String
    ) -> (navHref: String?, ncxHref: String?) {
        guard !opf.contains("<!DOCTYPE") else { return (nil, nil) }
        let parser = XMLParser(data: Data(opf.utf8))
        let index = NavigationManifest()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = index
        guard parser.parse() else { return (nil, nil) }
        return (index.nav, index.toc.flatMap { index.hrefs[$0] } ?? index.ncx)
    }

    private final class NavigationManifest: NSObject, XMLParserDelegate {
        var hrefs = [String: String]()
        var nav: String?
        var ncx: String?
        var toc: String?
        private var elements = [String]()

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            defer { elements.append(elementName) }
            if elementName == "spine", elements == ["package"] { toc = attributes["toc"] }
            guard elements == ["package", "manifest"], elementName == "item",
                  let href = attributes["href"] else { return }
            if let id = attributes["id"] { hrefs[id] = href }
            if nav == nil, attributes["properties"]?.split(whereSeparator: { $0.isWhitespace }).contains("nav") == true {
                nav = href
            }
            if ncx == nil, attributes["media-type"] == "application/x-dtbncx+xml" { ncx = href }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?) {
            _ = elements.popLast()
        }
    }
}
