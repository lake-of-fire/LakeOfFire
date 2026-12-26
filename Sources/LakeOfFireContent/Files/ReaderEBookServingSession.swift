import CryptoKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum ReaderEBookServingError: Error, Equatable, Sendable {
    case invalidSource
    case unavailableSession
    case sessionRequired
    case capacityExceeded
    case mismatchedResource
}

/// The parser, fingerprint, and resource responses all own this exact private
/// snapshot. Creating this value does not associate or mutate reading progress.
/// Strict-v1 rejection must leave the caller's original file and history intact.
public final class ReaderEBookServingPackage: Sendable {
    public let sourceURL: URL
    public let fingerprint: ReaderEBookPackageFingerprint
    public let entries: [ReaderPackageEntryMetadata]
    public let preloadedBootstrapTexts: [String: String]
    private let snapshot: ReaderEBookPackageSnapshot
    private let source: ReaderPackageEntrySource
    private let resources: [Data: ReaderEBookPackageFingerprint.Resource]
    private let stylesheetPaths: Set<Data>
    fileprivate let fontObfuscation: ReaderEBookFontObfuscation

    public init(sourceURL: URL, snapshot: ReaderEBookPackageSnapshot,
                packageDocumentPath: String? = nil,
                limits: ReaderEBookFingerprintLimits = .default) throws {
        guard sourceURL.baseURL == nil, sourceURL.scheme == "ebook",
              sourceURL.host == "ebook", sourceURL.user == nil,
              sourceURL.password == nil, sourceURL.port == nil,
              sourceURL.pathComponents.starts(with: ["/", "load"]) else {
            throw ReaderEBookServingError.invalidSource
        }
        // Validate before opening the generic ZIP reader: its dependency may
        // interpret header metadata differently or without the v1 bounds checks.
        let selectedPath = try ReaderEBookRenditionSelection.path(in: snapshot, preferred: packageDocumentPath, limits: limits)
        let fingerprint = try snapshot.fingerprint(packageDocumentPath: selectedPath, limits: limits)
        let source = try ReaderPackageEntrySource(localURL: snapshot.packageURL)
        let entries = try source.enumerateEntries()
        let resources = Dictionary(uniqueKeysWithValues: fingerprint.resources.map {
            (Data($0.path.utf8), $0)
        })
        guard entries.count == resources.count,
              Set(entries.map { Data($0.path.utf8) }) == Set(resources.keys),
              entries.allSatisfy({ entry in
                  guard entry.size >= 0, let resource = resources[Data(entry.path.utf8)] else { return false }
                  return UInt64(entry.size) == resource.byteCount
              }) else { throw ReaderEBookServingError.mismatchedResource }
        try snapshot.validateObservation(snapshot.observationToken)
        let bootstrapMaxBytes = 512 * 1024
        var cachedBootstrapBytes = [String: Data]()
        let readCachedEntry: (String) throws -> Data = { path in
            if let cached = cachedBootstrapBytes[path] {
                return cached
            }
            let data = try Self.readVerifiedEntry(subpath: path, snapshot: snapshot, source: source, resources: resources)
            if data.count <= bootstrapMaxBytes {
                switch path {
                case "META-INF/container.xml", selectedPath, "META-INF/encryption.xml":
                    cachedBootstrapBytes[path] = data
                default:
                    break
                }
            }
            return data
        }
        let fontObfuscation = try ReaderEBookFontObfuscation.prepare(
            entries: entries, packageDocumentPath: selectedPath,
            readEntry: readCachedEntry
        )
        let stylesheetPaths: Set<Data>
        if let document = resources[Data(selectedPath.utf8)],
           document.byteCount <= ReaderEBookStylesheetManifest.maximumDocumentBytes {
            stylesheetPaths = try ReaderEBookStylesheetManifest.paths(
                in: readCachedEntry(selectedPath), documentPath: selectedPath
            )
        } else {
            stylesheetPaths = []
        }
        var bootstrapCandidates = ["META-INF/container.xml", selectedPath, "META-INF/encryption.xml"]
        var seenBootstrap = Set<String>()
        bootstrapCandidates = bootstrapCandidates.filter { seenBootstrap.insert($0).inserted }
        var preloadedBootstrapTexts = [String: String]()
        for subpath in bootstrapCandidates {
            guard let resource = resources[Data(subpath.utf8)],
                  resource.byteCount <= UInt64(bootstrapMaxBytes) else {
                continue
            }
            if let data = try? readCachedEntry(subpath),
               data.count <= bootstrapMaxBytes {
                // Match TextDecoder('utf-8') default behavior (strip UTF-8 BOM) so DOMParser
                // does not reject XML declarations preceded by U+FEFF.
                let textData = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
                if let utf8Text = String(data: textData, encoding: .utf8) {
                    preloadedBootstrapTexts[subpath] = utf8Text
                }
            }
        }
        try snapshot.validateObservation(snapshot.observationToken)
        self.fontObfuscation = fontObfuscation
        self.sourceURL = sourceURL
        self.snapshot = snapshot
        self.fingerprint = fingerprint
        self.source = source
        self.entries = entries
        self.resources = resources
        self.stylesheetPaths = stylesheetPaths
        self.preloadedBootstrapTexts = preloadedBootstrapTexts
    }

    /// Stable content observation for binding enrollment, unlike a session's
    /// random capability or the private snapshot's ephemeral ownership token.
    public var fileVersionToken: String { fingerprint.packageSHA256 }

    /// Look up the literal ZIP name without reading or normalizing its bytes.
    public func containsEntry(subpath: String) -> Bool {
        resources[Data(subpath.utf8)] != nil
    }

    fileprivate func validate() throws {
        try snapshot.validateObservation(snapshot.observationToken)
    }

    public func readEntry(subpath: String) throws -> Data {
        try Self.readVerifiedEntry(subpath: subpath, snapshot: snapshot, source: source, resources: resources)
    }

    private static func readVerifiedEntry(subpath: String, snapshot: ReaderEBookPackageSnapshot,
                                          source: ReaderPackageEntrySource,
                                          resources: [Data: ReaderEBookPackageFingerprint.Resource]) throws -> Data {
        try snapshot.validateObservation(snapshot.observationToken)
        guard let resource = resources[Data(subpath.utf8)] else {
            throw ReaderPackageEntrySourceError.entryNotFound
        }
        let bytes = try source.readEntry(subpath: subpath)
        try snapshot.validateObservation(snapshot.observationToken)
        guard UInt64(bytes.count) == resource.byteCount,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == resource.sha256 else {
            throw ReaderEBookServingError.mismatchedResource
        }
        return bytes
    }

    fileprivate func metadata(
        subpath: String, data: Data, nativeResource: Bool
    ) throws -> ReaderPackageEntryResponseMetadata {
        try validate()
        let key = Data(subpath.utf8)
        guard resources[key] != nil else {
            throw ReaderPackageEntrySourceError.entryNotFound
        }
        let metadata = try source.mimeType(subpath: subpath, data: data)
        guard nativeResource, metadata.mimeType == "application/octet-stream",
              stylesheetPaths.contains(key) else { return metadata }
        return ReaderPackageEntrySource.textResponseMetadata(mimeType: "text/css", data: data)
    }
}

/// One native-issued document capability. A retained lease keeps its snapshot
/// alive, but withdrawal still revokes publication by already queued requests.
/// The lock protects only revocation, never file IO or arbitrary callbacks.
public final class ReaderEBookServingLease: @unchecked Sendable {
    public let id: String
    public let generationID: String
    public let package: ReaderEBookServingPackage
    private let lock = NSLock()
    private var revoked = false
    private var rawEntryCache = [String: Data]()
    private static let rawEntryCacheLimit = 2
    private static let rawEntryCacheMaxBytes = 512 * 1024

    fileprivate init(package: ReaderEBookServingPackage) {
        id = UUID().uuidString.lowercased()
        generationID = "g1-" + SHA256.hash(data: Data(("ebook-serving-v1\0" + id).utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.package = package
    }

    fileprivate func revoke() {
        lock.lock()
        revoked = true
        rawEntryCache.removeAll()
        lock.unlock()
    }

    internal var cachedEntryCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return rawEntryCache.count
    }

    public func validate() throws {
        lock.lock(); let active = !revoked; lock.unlock()
        guard active else { throw ReaderEBookServingError.unavailableSession }
        try package.validate()
        lock.lock(); let stillActive = !revoked; lock.unlock()
        guard stillActive else { throw ReaderEBookServingError.unavailableSession }
    }

    public func readEntry(subpath: String) throws -> Data {
        try validate()
        let data = try package.readEntry(subpath: subpath)
        try validate()
        return data
    }

    /// Reads an entry with a tiny bounded cache (up to 2 entries, <=512KB each)
    /// so cold-open prewarm, native bootstrap, and `/processed-section` inflate
    /// the initial EPUB chapter from the ZIP only once.
    public func readCachedEntry(subpath: String, maxCachedBytes: Int = 512 * 1024) throws -> Data {
        try validate()
        lock.lock()
        let cached = rawEntryCache[subpath]
        lock.unlock()
        if let cached {
            try validate()
            return cached
        }
        let data = try package.readEntry(subpath: subpath)
        try validate()
        let effectiveMax = min(maxCachedBytes, Self.rawEntryCacheMaxBytes)
        if data.count <= effectiveMax {
            lock.lock()
            if !revoked {
                if rawEntryCache.count >= Self.rawEntryCacheLimit, rawEntryCache[subpath] == nil {
                    rawEntryCache.removeAll(keepingCapacity: true)
                }
                rawEntryCache[subpath] = data
            }
            lock.unlock()
        }
        return data
    }

    /// For direct native HTML/CSS resource loads only. Raw /entry consumers
    /// still own their JS decoder and must continue using readEntry.
    public func readNativeResource(subpath: String) throws -> Data {
        let rawBytes = try readEntry(subpath: subpath)
        // readEntry validates the authentic obfuscated bytes, not decoded data.
        let data = try package.fontObfuscation.decode(rawBytes, subpath: subpath)
        try validate()
        return data
    }

    public func metadata(subpath: String, data: Data) throws -> ReaderPackageEntryResponseMetadata {
        try responseMetadata(subpath: subpath, data: data, nativeResource: false)
    }

    public func nativeResourceMetadata(subpath: String, data: Data) throws -> ReaderPackageEntryResponseMetadata {
        try responseMetadata(subpath: subpath, data: data, nativeResource: true)
    }

    private func responseMetadata(
        subpath: String, data: Data, nativeResource: Bool
    ) throws -> ReaderPackageEntryResponseMetadata {
        try validate()
        let metadata = try package.metadata(subpath: subpath, data: data, nativeResource: nativeResource)
        try validate()
        return metadata
    }
}

/// Per-reader registration, not a global source-URL cache. Core installs a
/// verified package before issuing loadEBook(packageSessionID:). Every package
/// request carries that capability; a malformed/unknown/revoked capability must
/// never fall back to the original pathname or another window's latest copy.
public final class ReaderEBookServingSessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [String: ReaderEBookServingLease] = [:]
    private var requiresSession = false
    private var closed = false
    private let maximumSessions: Int

    public init(maximumSessions: Int = 8) {
        self.maximumSessions = max(1, maximumSessions)
    }

    deinit { close() }

    public func install(_ package: ReaderEBookServingPackage) throws -> ReaderEBookServingLease {
        try package.validate()
        let lease = ReaderEBookServingLease(package: package)
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw ReaderEBookServingError.unavailableSession }
        guard leases.count < maximumSessions else { throw ReaderEBookServingError.capacityExceeded }
        requiresSession = true
        leases[lease.id] = lease
        return lease
    }

    /// nil means this reader has never enabled session-bound serving. Once it
    /// has, absence is an error even after all leases are withdrawn.
    public func capture(sourceURL: URL, sessionID: String?, generationID: String? = nil) throws -> ReaderEBookServingLease? {
        lock.lock()
        let isClosed = closed
        let required = requiresSession
        let lease = sessionID.flatMap { leases[$0] }
        lock.unlock()
        guard !isClosed else { throw ReaderEBookServingError.unavailableSession }
        guard let sessionID else {
            guard !required else { throw ReaderEBookServingError.sessionRequired }
            return nil
        }
        guard Self.isCanonicalSessionID(sessionID), let lease,
              lease.package.sourceURL.absoluteString.utf8.elementsEqual(sourceURL.absoluteString.utf8),
              generationID.map({ $0.utf8.elementsEqual(lease.generationID.utf8) }) != false else {
            throw ReaderEBookServingError.unavailableSession
        }
        try lease.validate()
        return lease
    }

    public func withdraw(_ lease: ReaderEBookServingLease) {
        lock.lock()
        guard leases[lease.id] === lease else { lock.unlock(); return }
        leases.removeValue(forKey: lease.id)
        // Revoke under the membership lock: capture cannot see a removed member
        // as live while withdrawal returns. No IO/callback runs under this lock.
        lease.revoke()
        lock.unlock()
    }

    public func close() {
        lock.lock()
        closed = true
        let old = Array(leases.values)
        leases.removeAll()
        old.forEach { $0.revoke() }
        lock.unlock()
    }

    fileprivate func validateLegacyAccess() throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !requiresSession else { throw ReaderEBookServingError.sessionRequired }
    }

    public static func isCanonicalSessionID(_ value: String) -> Bool {
        guard value.utf8.count == 36, let uuid = UUID(uuidString: value) else { return false }
        return value.utf8.elementsEqual(uuid.uuidString.lowercased().utf8)
    }
}

/// A stable reader registration. Replacing its store revokes that reader's
/// captured requests without closing a store that another window still owns.
public final class ReaderEBookServingSessionBinding: @unchecked Sendable {
    private let lock = NSLock()
    private var store: ReaderEBookServingSessionStore
    private var generation = UUID()

    public init(store: ReaderEBookServingSessionStore = ReaderEBookServingSessionStore()) {
        self.store = store
    }

    public var currentStore: ReaderEBookServingSessionStore {
        lock.lock(); defer { lock.unlock() }; return store
    }

    public func replace(with store: ReaderEBookServingSessionStore) {
        lock.lock(); defer { lock.unlock() }
        if self.store !== store { self.store = store; generation = UUID() }
    }

    public func capture(sourceURL: URL, sessionID: String?, generationID: String? = nil) throws -> ReaderEBookServingAccess {
        lock.lock(); let store = self.store; let generation = self.generation; lock.unlock()
        let lease = try store.capture(sourceURL: sourceURL, sessionID: sessionID, generationID: generationID)
        let result = ReaderEBookServingAccess(sourceURL: sourceURL, lease: lease,
            binding: self, store: store, generation: generation)
        try result.validate()
        return result
    }

    fileprivate func matches(store: ReaderEBookServingSessionStore, generation: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.store === store && self.generation == generation
    }
}

public struct ReaderEBookServingAccess: Sendable {
    public let sourceURL: URL
    public let lease: ReaderEBookServingLease?
    fileprivate let binding: ReaderEBookServingSessionBinding
    fileprivate let store: ReaderEBookServingSessionStore
    fileprivate let generation: UUID

    public func validate() throws {
        try Task.checkCancellation()
        guard binding.matches(store: store, generation: generation) else {
            throw ReaderEBookServingError.unavailableSession
        }
        if let lease { try lease.validate() }
        else { try store.validateLegacyAccess() }
        guard binding.matches(store: store, generation: generation) else {
            throw ReaderEBookServingError.unavailableSession
        }
    }
}

/// Only direct, namespaced items from the selected OPF can authorize native CSS.
/// This parser has no authority over archive membership or raw resource reads.
private final class ReaderEBookStylesheetManifest: NSObject, XMLParserDelegate {
    static let maximumDocumentBytes: UInt64 = 1_048_576
    private static let namespace = "http://www.idpf.org/2007/opf"

    private let directory: [String]
    private var depth = 0
    private var elementCount = 0
    private var manifestCount = 0
    private var insideManifest = false
    private var rejected = false
    private var seen = Set<Data>()
    private var stylesheets = Set<Data>()

    private init(documentPath: String) {
        directory = documentPath.split(separator: "/").dropLast().map(String.init)
    }

    static func paths(in data: Data, documentPath: String) throws -> Set<Data> {
        try Task.checkCancellation()
        guard UInt64(data.count) <= maximumDocumentBytes else { return [] }
        let delegate = Self(documentPath: documentPath)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        try Task.checkCancellation()
        guard parsed, parser.parserError == nil, !delegate.rejected, delegate.manifestCount == 1 else { return [] }
        return delegate.stylesheets
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        elementCount += 1
        guard depth <= 64, elementCount <= 25_000, !Task.isCancelled else {
            reject(parser)
            return
        }
        if depth == 1 && (name != "package" || namespaceURI != Self.namespace) {
            reject(parser)
            return
        }
        if depth == 2, namespaceURI == Self.namespace, name == "manifest" {
            manifestCount += 1
            insideManifest = true
        }
        guard depth == 3, insideManifest, namespaceURI == Self.namespace, name == "item",
              let href = attributes["href"], let path = localPath(href) else { return }
        let key = Data(path.utf8)
        guard seen.insert(key).inserted else {
            stylesheets.remove(key)
            return
        }
        if attributes["media-type"]?.lowercased() == "text/css" {
            stylesheets.insert(key)
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2 { insideManifest = false }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        reject(parser)
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                publicID: String?, systemID: String?) {
        reject(parser)
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        reject(parser)
        return nil
    }

    private func reject(_ parser: XMLParser) {
        rejected = true
        parser.abortParsing()
    }

    private func localPath(_ href: String) -> String? {
        let trimmed = href.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        let reference = trimmed.prefix { $0 != "?" && $0 != "#" }
        guard !reference.isEmpty, !reference.hasPrefix("//"),
              !reference.prefix(while: { $0 != "/" }).contains(":") else { return nil }
        let absolute = reference.hasPrefix("/")
        var components = absolute ? [] : directory
        let path = absolute ? reference.dropFirst() : reference
        for encoded in path.split(separator: "/", omittingEmptySubsequences: false) {
            if encoded == "." { continue }
            if encoded == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
                continue
            }
            guard let component = String(encoded).removingPercentEncoding,
                  !component.isEmpty, component != ".", component != "..",
                  !component.contains("/"), !component.contains("\\"),
                  !component.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
                return nil
            }
            components.append(component)
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }
}
