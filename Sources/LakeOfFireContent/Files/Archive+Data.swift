import CryptoKit
import Foundation
import LakeOfFireCore
import SwiftUIWebView
import UniformTypeIdentifiers
import ZIPFoundation

private extension Archive {
    // ZIPFoundation's string subscript accepts canonically equivalent names.
    // Both the convenience API and the package source need literal ZIP names.
    func fileEntry(atExactPath path: String) -> Entry? {
        first { $0.type == .file && $0.path.utf8.elementsEqual(path.utf8) }
    }
}

public extension Archive {
    func data(for subpath: String) -> Data? {
        guard let subpath = try? ReaderPackageEntrySource.sanitizeSubpath(subpath),
              let entry = fileEntry(atExactPath: subpath) else { return nil }

        // This convenience API predates ReaderPackageEntrySource. Keep it
        // bounded as it is also used by callers handling untrusted archives.
        guard entry.uncompressedSize <= UInt64(ReaderPackageResourceLimits.default.maxEntryBytes) else {
            return nil
        }
        
        var data = Data()
        var actualSize: Int64 = 0
        do {
            let checksum = try self.extract(entry) { chunk in
                try Task.checkCancellation()
                let chunkSize = Int64(chunk.count)
                let (newSize, overflow) = actualSize.addingReportingOverflow(chunkSize)
                guard !overflow, newSize <= ReaderPackageResourceLimits.default.maxEntryBytes else {
                    throw ReaderPackageEntrySourceError.actualEntrySizeExceeded(
                        path: entry.path,
                        size: overflow ? Int64.max : newSize,
                        limit: ReaderPackageResourceLimits.default.maxEntryBytes
                    )
                }
                actualSize = newSize
                data.append(chunk)
            }
            guard checksum == entry.checksum,
                  actualSize == Int64(entry.uncompressedSize) else { return nil }
            return data
        } catch {
            return nil
        }
    }
}

/// Limits applied while inspecting or extracting a package. ZIP headers are
/// untrusted input: advertised sizes are checked before allocation, and the
/// consumer is checked again while decompression produces bytes.
public struct ReaderPackageResourceLimits: Sendable, Equatable {
    public let maxEntryCount: Int
    public let maxEntryBytes: Int64
    public let maxAggregateUncompressedBytes: Int64

    public init(
        maxEntryCount: Int = 100_000,
        maxEntryBytes: Int64 = 64 * 1024 * 1024,
        maxAggregateUncompressedBytes: Int64 = 8 * 1024 * 1024 * 1024
    ) {
        self.maxEntryCount = max(0, maxEntryCount)
        self.maxEntryBytes = max(0, maxEntryBytes)
        self.maxAggregateUncompressedBytes = max(0, maxAggregateUncompressedBytes)
    }

    public static let `default` = Self()

    /// Container metadata should be small. This also bounds a malformed EPUB
    /// before XMLParser is given any input.
    public static let metadata = Self(
        maxEntryCount: 25_000,
        maxEntryBytes: 8 * 1024 * 1024,
        maxAggregateUncompressedBytes: 8 * 1024 * 1024 * 1024
    )

    /// Images need more room than package metadata, but still must not be
    /// allowed to expand without bound in a WebKit scheme request.
    public static let image = Self(
        maxEntryCount: 100_000,
        maxEntryBytes: 128 * 1024 * 1024,
        maxAggregateUncompressedBytes: 8 * 1024 * 1024 * 1024
    )
}

public struct ReaderPackageEntryMetadata: Codable, Hashable, Sendable {
    public let path: String
    public let size: Int

    public init(path: String, size: Int) {
        self.path = path
        self.size = size
    }

    // Canonically equivalent names can identify different entries in a ZIP.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(size)
        hasher.combine(Data(path.utf8))
    }
}

public struct ReaderPackageEntryResponseMetadata: Sendable {
    public let mimeType: String
    public let textEncodingName: String?

    public init(mimeType: String, textEncodingName: String?) {
        self.mimeType = mimeType
        self.textEncodingName = textEncodingName
    }
}

public enum ReaderPackageEntrySourceError: Swift.Error, Sendable {
    case invalidSubpath
    case entryNotFound
    case unsupportedSource
    case packageCorrupt
    case entryCountExceeded(limit: Int)
    case entrySizeExceeded(path: String, size: Int64, limit: Int64)
    case aggregateSizeExceeded(size: Int64, limit: Int64)
    case actualEntrySizeExceeded(path: String, size: Int64, limit: Int64)
    case entrySizeMismatch(path: String, expected: Int64, actual: Int64)
}

public struct ReaderPackageEntrySource: Sendable {
    public enum Kind: Sendable {
        case directory(rootURL: URL)
        case archive(fileURL: URL)
    }

    private let kind: Kind
    private let limits: ReaderPackageResourceLimits

    fileprivate var backingURL: URL {
        switch kind {
        case .directory(let rootURL): return rootURL
        case .archive(let fileURL): return fileURL
        }
    }

    public init(
        localURL: URL,
        limits: ReaderPackageResourceLimits = .default
    ) throws {
        self.limits = limits
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            kind = .directory(rootURL: localURL.standardizedFileURL)
            return
        }

        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw ReaderPackageEntrySourceError.unsupportedSource
        }

        // Open once during construction so malformed ZIP structures are
        // reported as a typed package error instead of leaking a
        // ZIPFoundation implementation error from a later request.
        do {
            _ = try Archive(url: localURL, accessMode: .read)
        } catch {
            throw ReaderPackageEntrySourceError.packageCorrupt
        }

        kind = .archive(fileURL: localURL.standardizedFileURL)
    }

    public func enumerateEntries() throws -> [ReaderPackageEntryMetadata] {
        switch kind {
        case .directory(let rootURL):
            return try enumerateDirectoryEntries(rootURL: rootURL)
        case .archive(let fileURL):
            return try enumerateArchiveEntries(fileURL: fileURL)
        }
    }

    public func readEntry(subpath rawSubpath: String) throws -> Data {
        let subpath = try Self.sanitizeSubpath(rawSubpath)
        switch kind {
        case .directory(let rootURL):
            let fileURL = try Self.resolveDirectoryURL(rootURL: rootURL, subpath: subpath)
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw ReaderPackageEntrySourceError.entryNotFound
            }
            let advertisedSize = Int64(values.fileSize ?? 0)
            guard advertisedSize <= limits.maxEntryBytes else {
                throw ReaderPackageEntrySourceError.entrySizeExceeded(
                    path: subpath,
                    size: advertisedSize,
                    limit: limits.maxEntryBytes
                )
            }
            return try Self.readFile(
                at: fileURL,
                subpath: subpath,
                limit: limits.maxEntryBytes
            )
        case .archive(let fileURL):
            let archive: Archive
            do {
                archive = try Archive(url: fileURL, accessMode: .read)
            } catch {
                throw ReaderPackageEntrySourceError.packageCorrupt
            }
            guard let entry = archive.fileEntry(atExactPath: subpath) else {
                throw ReaderPackageEntrySourceError.entryNotFound
            }
            let advertisedSize = try Self.checkedSize(of: entry)
            guard advertisedSize <= limits.maxEntryBytes else {
                throw ReaderPackageEntrySourceError.entrySizeExceeded(
                    path: subpath,
                    size: advertisedSize,
                    limit: limits.maxEntryBytes
                )
            }
            var data = Data()
            var actualSize: Int64 = 0
            do {
                let checksum = try archive.extract(entry, bufferSize: 65_536, skipCRC32: false) { chunk in
                    try Task.checkCancellation()
                    let chunkSize = Int64(chunk.count)
                    let (newSize, overflow) = actualSize.addingReportingOverflow(chunkSize)
                    guard !overflow, newSize <= limits.maxEntryBytes else {
                        throw ReaderPackageEntrySourceError.actualEntrySizeExceeded(
                            path: subpath,
                            size: overflow ? Int64.max : newSize,
                            limit: limits.maxEntryBytes
                        )
                    }
                    actualSize = newSize
                    data.append(chunk)
                }
                guard actualSize == advertisedSize else {
                    throw ReaderPackageEntrySourceError.entrySizeMismatch(
                        path: subpath,
                        expected: advertisedSize,
                        actual: actualSize
                    )
                }
                guard checksum == entry.checksum else {
                    throw ReaderPackageEntrySourceError.packageCorrupt
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ReaderPackageEntrySourceError {
                throw error
            } catch {
                throw ReaderPackageEntrySourceError.packageCorrupt
            }
            return data
        }
    }

    public func mimeType(subpath rawSubpath: String) throws -> ReaderPackageEntryResponseMetadata {
        let subpath = try Self.sanitizeSubpath(rawSubpath)
        let fileExtension = (subpath as NSString).pathExtension.lowercased()
        if let metadata = Self.knownResponseMetadata(forExtension: fileExtension) {
            return metadata
        }
        let type = fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)
        let mimeType = type?.preferredMIMEType ?? "application/octet-stream"
        let textEncodingName = Self.isUTF8TextType(utType: type, mimeType: mimeType) ? "utf-8" : nil
        return ReaderPackageEntryResponseMetadata(mimeType: mimeType, textEncodingName: textEncodingName)
    }

    public func mimeType(
        subpath rawSubpath: String,
        data: Data
    ) throws -> ReaderPackageEntryResponseMetadata {
        let metadata = try mimeType(subpath: rawSubpath)
        guard metadata.textEncodingName != nil else { return metadata }
        return Self.textResponseMetadata(mimeType: metadata.mimeType, data: data)
    }

    static func textResponseMetadata(mimeType: String, data: Data) -> ReaderPackageEntryResponseMetadata {
        return ReaderPackageEntryResponseMetadata(
            mimeType: mimeType,
            textEncodingName: Self.detectedTextEncoding(in: data).ianaName
        )
    }

    public static func decodeText(_ data: Data) -> String {
        let encoding = detectedTextEncoding(in: data).foundationEncoding
        if let decoded = String(data: data, encoding: encoding) {
            return decoded
        }
        return String(decoding: data, as: UTF8.self)
    }

    private struct DetectedTextEncoding {
        let ianaName: String
        let foundationEncoding: String.Encoding
    }

    private static func detectedTextEncoding(in data: Data) -> DetectedTextEncoding {
        let prefix = Array(data.prefix(4))
        if prefix.starts(with: [0xEF, 0xBB, 0xBF]) {
            return DetectedTextEncoding(ianaName: "utf-8", foundationEncoding: .utf8)
        }
        if prefix.starts(with: [0xFF, 0xFE]) {
            return DetectedTextEncoding(ianaName: "utf-16le", foundationEncoding: .utf16)
        }
        if prefix.starts(with: [0xFE, 0xFF]) {
            return DetectedTextEncoding(ianaName: "utf-16be", foundationEncoding: .utf16)
        }
        if prefix.count == 4 {
            if prefix[1] == 0x00,
               prefix[3] == 0x00,
               prefix[0] != 0x00 || prefix[2] != 0x00 {
                return DetectedTextEncoding(
                    ianaName: "utf-16le",
                    foundationEncoding: .utf16LittleEndian
                )
            }
            if prefix[0] == 0x00,
               prefix[2] == 0x00,
               prefix[1] != 0x00 || prefix[3] != 0x00 {
                return DetectedTextEncoding(
                    ianaName: "utf-16be",
                    foundationEncoding: .utf16BigEndian
                )
            }
        }
        return DetectedTextEncoding(ianaName: "utf-8", foundationEncoding: .utf8)
    }

    private static func knownResponseMetadata(forExtension fileExtension: String) -> ReaderPackageEntryResponseMetadata? {
        let mimeType: String
        switch fileExtension {
        case "xhtml":
            mimeType = "application/xhtml+xml"
        case "html", "htm":
            mimeType = "text/html"
        case "opf":
            mimeType = "application/oebps-package+xml"
        case "ncx":
            mimeType = "application/x-dtbncx+xml"
        case "xml":
            mimeType = "application/xml"
        case "svg":
            mimeType = "image/svg+xml"
        case "css":
            mimeType = "text/css"
        case "js", "mjs":
            mimeType = "text/javascript"
        case "json":
            mimeType = "application/json"
        case "txt":
            mimeType = "text/plain"
        default:
            return nil
        }
        return ReaderPackageEntryResponseMetadata(
            mimeType: mimeType,
            textEncodingName: "utf-8"
        )
    }

    public static func sanitizeSubpath(_ rawSubpath: String) throws -> String {
        // This is an already-decoded archive path, not an authored URI.
        // Whitespace is part of the filename and must retain its identity.
        guard !rawSubpath.isEmpty,
              !rawSubpath.hasPrefix("/"),
              !rawSubpath.contains("\\") else {
            throw ReaderPackageEntrySourceError.invalidSubpath
        }

        let components = rawSubpath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw ReaderPackageEntrySourceError.invalidSubpath
        }

        let normalized = components.joined(separator: "/")
        guard !normalized.isEmpty else {
            throw ReaderPackageEntrySourceError.invalidSubpath
        }
        return normalized
    }

    public static func resolveDirectoryURL(rootURL: URL, subpath rawSubpath: String) throws -> URL {
        let subpath = try sanitizeSubpath(rawSubpath)
        let resolvedRootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedURL = resolvedRootURL
            .appendingPathComponent(subpath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootComponents = resolvedRootURL.pathComponents
        let resolvedComponents = resolvedURL.pathComponents
        guard resolvedComponents.count > rootComponents.count,
              Array(resolvedComponents.prefix(rootComponents.count)) == rootComponents else {
            throw ReaderPackageEntrySourceError.invalidSubpath
        }
        return resolvedURL
    }

    private func enumerateDirectoryEntries(rootURL: URL) throws -> [ReaderPackageEntryMetadata] {
        let standardizedRootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(
            at: standardizedRootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            // Hidden files are still package entries. Omitting them here
            // would let an oversized hidden file bypass the aggregate budget
            // while remaining directly readable by subpath.
            options: []
        )

        var entries = [ReaderPackageEntryMetadata]()
        var entryCount = 0
        var aggregateSize: Int64 = 0
        while let fileURL = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            entryCount += 1
            guard entryCount <= limits.maxEntryCount else {
                throw ReaderPackageEntrySourceError.entryCountExceeded(limit: limits.maxEntryCount)
            }
            let relativePath = try Self.relativeSubpath(fileURL: fileURL, rootURL: standardizedRootURL)
            let subpath = try Self.sanitizeSubpath(relativePath)
            guard let resolvedURL = try? Self.resolveDirectoryURL(
                rootURL: standardizedRootURL,
                subpath: subpath
            ) else {
                // Do not descend through a symlink that escapes the package.
                enumerator?.skipDescendants()
                continue
            }
            let values = try fileURL.resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            )
            if values.isSymbolicLink == true {
                // A symlink is a valid package entry only when its resolved
                // target remains inside this package.  Keep safe internal
                // aliases addressable, while the same containment check
                // excludes links that escape the package root.
                enumerator?.skipDescendants()
                guard let resolvedValues = try? resolvedURL.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]
                ),
                resolvedValues.isRegularFile == true else {
                    continue
                }
                let size = Int64(resolvedValues.fileSize ?? 0)
                try Self.validateEntry(
                    path: subpath,
                    size: size,
                    aggregateSize: &aggregateSize,
                    limits: limits
                )
                entries.append(
                    ReaderPackageEntryMetadata(
                        path: subpath,
                        size: Int(min(size, Int64(Int.max)))
                    )
                )
                continue
            }
            guard values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            try Self.validateEntry(
                path: subpath,
                size: size,
                aggregateSize: &aggregateSize,
                limits: limits
            )
            entries.append(ReaderPackageEntryMetadata(path: subpath, size: Int(min(size, Int64(Int.max)))))
        }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func relativeSubpath(fileURL: URL, rootURL: URL) throws -> String {
        let standardizedRootURL = rootURL.standardizedFileURL
        let standardizedFileURL = fileURL.standardizedFileURL
        let rootComponents = standardizedRootURL.pathComponents
        let fileComponents = standardizedFileURL.pathComponents

        guard fileComponents.count > rootComponents.count,
              Array(fileComponents.prefix(rootComponents.count)) == rootComponents else {
            throw ReaderPackageEntrySourceError.invalidSubpath
        }

        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }

    private func enumerateArchiveEntries(fileURL: URL) throws -> [ReaderPackageEntryMetadata] {
        let archive: Archive
        do {
            archive = try Archive(url: fileURL, accessMode: .read)
        } catch {
            throw ReaderPackageEntrySourceError.packageCorrupt
        }

        var seenSubpaths = Set<Data>()
        var entries = [ReaderPackageEntryMetadata]()
        var entryCount = 0
        var aggregateSize: Int64 = 0
        for entry in archive {
            try Task.checkCancellation()
            entryCount += 1
            guard entryCount <= limits.maxEntryCount else {
                throw ReaderPackageEntrySourceError.entryCountExceeded(limit: limits.maxEntryCount)
            }
            guard entry.type == .file else { continue }
            let size = try Self.checkedSize(of: entry)
            try Self.validateAdvertisedSize(
                path: entry.path,
                size: size,
                aggregateSize: &aggregateSize,
                limits: limits
            )
            guard let subpath = try? Self.sanitizeSubpath(entry.path),
                  subpath.utf8.elementsEqual(entry.path.utf8),
                  seenSubpaths.insert(Data(subpath.utf8)).inserted else {
                continue
            }
            entries.append(ReaderPackageEntryMetadata(path: subpath, size: Int(size)))
        }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private static func checkedSize(of entry: Entry) throws -> Int64 {
        guard entry.uncompressedSize <= UInt64(Int64.max) else {
            throw ReaderPackageEntrySourceError.entrySizeExceeded(
                path: entry.path,
                size: Int64.max,
                limit: Int64.max
            )
        }
        return Int64(entry.uncompressedSize)
    }

    private static func validateAdvertisedSize(
        path: String,
        size: Int64,
        aggregateSize: inout Int64,
        limits: ReaderPackageResourceLimits
    ) throws {
        guard size <= limits.maxEntryBytes else {
            throw ReaderPackageEntrySourceError.entrySizeExceeded(
                path: path,
                size: size,
                limit: limits.maxEntryBytes
            )
        }
        let (newAggregate, overflow) = aggregateSize.addingReportingOverflow(size)
        guard !overflow, newAggregate <= limits.maxAggregateUncompressedBytes else {
            throw ReaderPackageEntrySourceError.aggregateSizeExceeded(
                size: overflow ? Int64.max : newAggregate,
                limit: limits.maxAggregateUncompressedBytes
            )
        }
        aggregateSize = newAggregate
    }

    private static func validateEntry(
        path: String,
        size: Int64,
        aggregateSize: inout Int64,
        limits: ReaderPackageResourceLimits
    ) throws {
        try validateAdvertisedSize(path: path, size: size, aggregateSize: &aggregateSize, limits: limits)
    }

    private static func readFile(at url: URL, subpath: String, limit: Int64) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        var actualSize: Int64 = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            let (newSize, overflow) = actualSize.addingReportingOverflow(Int64(chunk.count))
            guard !overflow, newSize <= limit else {
                throw ReaderPackageEntrySourceError.actualEntrySizeExceeded(
                    path: subpath,
                    size: overflow ? Int64.max : newSize,
                    limit: limit
                )
            }
            actualSize = newSize
            data.append(chunk)
        }
        return data
    }

    private static func isUTF8TextType(utType: UTType?, mimeType: String) -> Bool {
        if let utType, utType.conforms(to: .text) {
            return true
        }

        switch mimeType.lowercased() {
        case "application/xhtml+xml",
             "application/xml",
             "text/xml",
             "application/oebps-package+xml",
             "application/x-dtbncx+xml",
             "image/svg+xml",
             "text/css",
             "text/javascript",
             "application/javascript",
             "application/json",
             "text/html",
             "text/plain":
            return true
        default:
            return mimeType.hasSuffix("+xml")
        }
    }
}

public actor ReaderPackageEntrySourceCache {
    public static let shared = ReaderPackageEntrySourceCache()
    public struct CachedSource: Sendable {
        public let source: ReaderPackageEntrySource
        public let entries: [ReaderPackageEntryMetadata]
        public let generationID: String
        private let entrySizes: [Data: Int]
        fileprivate var preparedFontObfuscation: Result<ReaderEBookFontObfuscation, Error>?

        public init(source: ReaderPackageEntrySource, entries: [ReaderPackageEntryMetadata], generationID: String) {
            self.source = source
            self.entries = entries
            self.generationID = generationID
            var sizes = [Data: Int](minimumCapacity: entries.count)
            for entry in entries {
                let key = Data(entry.path.utf8)
                if sizes[key] == nil { sizes[key] = entry.size }
            }
            entrySizes = sizes
            preparedFontObfuscation = nil
        }

        public func entrySize(subpath: String) -> Int? {
            entrySizes[Data(subpath.utf8)]
        }

        // A captured legacy generation must not borrow replacement bytes or
        // decoder metadata after waiting outside the cache actor. Preserve the
        // immutable-package/root-observation contract used by cache lookup.
        public func validateGeneration() throws {
            try Task.checkCancellation()
            let token = try ReaderPackageEntrySourceCache.freshnessToken(for: source.backingURL)
            guard generationID == ReaderPackageEntrySourceCache.generationID(for: token) else {
                throw ReaderEBookPackageSnapshotError.sourceChanged
            }
        }

        /// A destructive library action also needs to detect child changes
        /// in a directory package whose root observation stayed unchanged.
        public func validatedBookRevision() throws -> String {
            try validateGeneration()
            if try ReaderEBookPackageSnapshot.sourceVersionToken(at: source.backingURL) != nil {
                return generationID
            }
            guard let version = try ReaderEBookPackageSnapshot.candidateVersionToken(at: source.backingURL) else {
                throw ReaderEBookPackageSnapshotError.sourceChanged
            }
            try validateGeneration()
            return version
        }

        public func readEntry(subpath: String) throws -> Data {
            try validateGeneration()
            // A case-insensitive filesystem can resolve unlisted spellings.
            // Only serve names advertised by this captured generation.
            guard entrySize(subpath: subpath) != nil else {
                _ = try ReaderPackageEntrySource.sanitizeSubpath(subpath)
                throw ReaderPackageEntrySourceError.entryNotFound
            }
            let data = try source.readEntry(subpath: subpath)
            try validateGeneration()
            return data
        }

        /// Native HTML/CSS bypasses Foliate's decoder. Keep raw /entry reads
        /// separate and derive instructions only from this captured source.
        public func readNativeResource(subpath rawSubpath: String) throws -> Data {
            try validateGeneration()
            let subpath = try ReaderPackageEntrySource.sanitizeSubpath(rawSubpath)
            let fontObfuscation: ReaderEBookFontObfuscation
            if let preparedFontObfuscation {
                fontObfuscation = try preparedFontObfuscation.get()
            } else {
                // Preserve the public initializer for externally constructed
                // values; production cache generations always retain a result.
                fontObfuscation = try ReaderEBookFontObfuscation.prepare(
                    entrySize: entrySize(subpath:), packageDocumentPath: nil
                ) { try readEntry(subpath: $0) }
            }
            let rawBytes = try readEntry(subpath: subpath)
            let data = try fontObfuscation.decode(rawBytes, subpath: subpath)
            try validateGeneration()
            return data
        }

        public func mimeType(subpath: String, data: Data) throws -> ReaderPackageEntryResponseMetadata {
            try validateGeneration()
            let metadata = try source.mimeType(subpath: subpath, data: data)
            try validateGeneration()
            return metadata
        }
    }

    // A reader URL may be open on two drives at once. Each physical
    // location owns its own freshness check and slot in the bounded LRU.
    private struct CacheKey: Hashable {
        let readerURL: URL?
        let localURL: URL
    }

    private struct CacheRecord: Sendable {
        let source: CachedSource
        let freshnessToken: String
    }

    private let countLimit: Int
    private var cachedSources: [CacheKey: CacheRecord] = [:]
    private var accessOrder: [CacheKey] = []

    public init(countLimit: Int = 8) {
        self.countLimit = max(1, countLimit)
    }

    public func cachedSource(
        forPackageURL readerFileURL: URL,
        readerFileManager: ReaderFileManager
    ) async throws -> CachedSource {
        try Task.checkCancellation()
        let diagnosticLocalURL = Self.diagnosticLocalFileURL(forPackageURL: readerFileURL)
        let canonicalReaderBackingURL = readerFileManager.canonicalReaderBackingURL(for: readerFileURL) ?? readerFileURL
        func key(for localURL: URL) -> CacheKey {
            CacheKey(readerURL: diagnosticLocalURL == nil ? canonicalReaderBackingURL : nil,
                     localURL: localURL.standardizedFileURL)
        }
        func currentLocation() throws -> URL? {
            if let diagnosticLocalURL { return diagnosticLocalURL }
            return try readerFileManager.packageSourceLocation(for: canonicalReaderBackingURL)
        }
        if !cachedSources.isEmpty, let location = try currentLocation(),
           let cached = try freshCachedSource(forKey: key(for: location)) {
            return cached
        }
        let localURL: URL
        if let diagnosticLocalURL {
            localURL = diagnosticLocalURL
        } else {
            localURL = try await readerFileManager.resolveReadableLocalURL(forReaderBackingURL: canonicalReaderBackingURL)
        }
        try Task.checkCancellation()
        guard try currentLocation() == localURL else {
            throw ReaderEBookPackageSnapshotError.sourceChanged
        }
        let freshnessToken = try Self.freshnessToken(for: localURL)
        try Task.checkCancellation()

        // Another request may have populated the cache during resolution.
        let cacheKey = key(for: localURL)
        if let cached = cachedSources[cacheKey], cached.freshnessToken == freshnessToken {
            recordAccess(forKey: cacheKey)
            return cached.source
        }

        let source = try Self.preparedSource(for: localURL)
        let entries = try source.enumerateEntries()
        let generationID = Self.generationID(for: freshnessToken)
        var captured = CachedSource(source: source, entries: entries, generationID: generationID)
        // Prepare once for this generation under the existing actor. Preserve
        // native-only errors without making raw /entry depend on font metadata.
        let fontObfuscation = Result {
            try ReaderEBookFontObfuscation.prepare(entrySize: captured.entrySize(subpath:), packageDocumentPath: nil) {
                try captured.readEntry(subpath: $0)
            }
        }
        try Task.checkCancellation()
        guard try Self.freshnessToken(for: localURL) == freshnessToken else {
            throw ReaderEBookPackageSnapshotError.sourceChanged
        }
        captured.preparedFontObfuscation = fontObfuscation
        store(CacheRecord(source: captured, freshnessToken: freshnessToken), forKey: cacheKey)
        return captured
    }

    private func freshCachedSource(forKey cacheKey: CacheKey) throws -> CachedSource? {
        guard let cached = cachedSources[cacheKey] else {
            return nil
        }
        guard let freshnessToken = try? Self.freshnessToken(for: cacheKey.localURL),
              cached.freshnessToken == freshnessToken else {
            removeCachedSource(forKey: cacheKey)
            return nil
        }
        try Task.checkCancellation()
        recordAccess(forKey: cacheKey)
        return cached.source
    }

    private func store(_ record: CacheRecord, forKey cacheKey: CacheKey) {
        cachedSources[cacheKey] = record
        recordAccess(forKey: cacheKey)
        while cachedSources.count > countLimit, let oldestKey = accessOrder.first {
            removeCachedSource(forKey: oldestKey)
        }
    }

    private func recordAccess(forKey cacheKey: CacheKey) {
        accessOrder.removeAll { $0 == cacheKey }
        accessOrder.append(cacheKey)
    }

    private func removeCachedSource(forKey cacheKey: CacheKey) {
        cachedSources.removeValue(forKey: cacheKey)
        accessOrder.removeAll { $0 == cacheKey }
    }

#if DEBUG
    func cachedSourceCountForTesting() -> Int {
        cachedSources.count
    }

    func cachedSourcePathsInLRUOrderForTesting() -> [String] {
        accessOrder.map { $0.localURL.path }
    }
#endif

    private static func generationID(for freshnessToken: String) -> String {
        let digest = SHA256.hash(data: Data(freshnessToken.utf8))
        return "g1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func diagnosticLocalFileURL(forPackageURL readerFileURL: URL) -> URL? {
#if DEBUG
        guard let components = URLComponents(url: readerFileURL, resolvingAgainstBaseURL: false),
              let path = components.queryItems?.first(where: { $0.name == "diagnosticLocalFilePath" })?.value,
              !path.isEmpty else {
            return nil
        }
        let localURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            return nil
        }
        return localURL
#else
        return nil
#endif
    }

    private static func preparedSource(for localURL: URL) throws -> ReaderPackageEntrySource {
        try ReaderPackageEntrySource(localURL: localURL)
    }

    private static func freshnessToken(for localURL: URL) throws -> String {
        let standardizedURL = localURL.standardizedFileURL
        if let fileVersion = try ReaderEBookPackageSnapshot.sourceVersionToken(at: standardizedURL) {
            return "\(standardizedURL.path)|\(fileVersion)"
        }
        let values = try standardizedURL.resourceValues(forKeys: [
            .contentModificationDateKey,
            .fileSizeKey,
            .isDirectoryKey,
        ])
        let modificationDate = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let fileSize = values.fileSize ?? 0
        let isDirectory = values.isDirectory ?? false
        // Reader packages are immutable while loaded. Recursively rescanning a
        // directory here made every entry request O(package size) and performed
        // unbounded work before `enumerateEntries()` could apply its limits.
        // A reimport or relaunch creates a fresh source; root metadata is enough
        // to reject replacement/deletion during this actor's lifetime.
        return "\(standardizedURL.path)|\(modificationDate)|\(fileSize)|\(isDirectory)"
    }
}
