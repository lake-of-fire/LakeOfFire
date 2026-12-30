import Foundation
import UniformTypeIdentifiers
import SwiftUtilities

/// Lock-protected in-memory cache for bundled EPUB viewer HTML and `foliate-js`
/// ES modules. Eliminates per-module `Task.detached` + actor hops inside
/// `EbookURLSchemeHandler.webView(_:start:)` on cold and warm ebook opens.
final class EbookViewerAssetCache: @unchecked Sendable {
    struct CachedAsset: Sendable {
        let data: Data
        let mimeType: String
        let textEncodingName: String?
    }

    static let shared = EbookViewerAssetCache()

    /// Bundled ES module loaded by `ebook-viewer.html` (generated from
    /// `ebook-viewer.js` via `mise run build-ebook-viewer-bundle`).
    static let prewarmModuleRelativePaths: [String] = [
        "foliate-js/ebook-viewer.bundle.js",
    ]

    private static let viewerAssetsPrefix = "/load/viewer-assets/"
    static let sessionAssetToken: String = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    static let readerStylesheetWebPath = "/load/viewer-assets/reader-styles.css"
    static let readerEbookScriptWebPath = "/load/viewer-assets/reader-ebook.bundle.js"
    static let readerEbookLookupScriptWebPath = "/load/viewer-assets/reader-ebook-lookup.bundle.js"
    static let readerEbookManualReadScriptWebPath = "/load/viewer-assets/reader-ebook-manual-read.bundle.js"
    static let readerEbookReadAloudScriptWebPath = "/load/viewer-assets/reader-ebook-read-aloud.bundle.js"
    static let readerVerticalWritingScriptWebPath = "/load/viewer-assets/reader-vertical-writing.bundle.js"
    static let vendorTippyWebPath = "/load/viewer-assets/vendor-tippy.bundle.js"
    static let vendorDOMPurifyWebPath = "/load/viewer-assets/vendor-dompurify.bundle.js"

    private enum ExternalAssetEntry {
        case loaded(CachedAsset)
        case lazy(id: UUID, mimeType: String, textEncodingName: String?, loader: @Sendable () -> Data?)
    }

    private let lock = NSLock()
    private var dataByURL = [URL: Data]()
    private var assetByRelativePath = [String: CachedAsset]()
    private var cachedViewerHTML: CachedAsset?
    private var registeredExternalAssets = [String: ExternalAssetEntry]()

    func registerExternalViewerAsset(
        webPath: String,
        data: Data,
        mimeType: String,
        textEncodingName: String? = "utf-8"
    ) {
        guard Self.isValidExternalAssetWebPath(webPath) else { return }
        let entry = CachedAsset(data: data, mimeType: mimeType, textEncodingName: textEncodingName)
        lock.lock()
        registeredExternalAssets[webPath] = .loaded(entry)
        lock.unlock()
    }

    func registerExternalViewerAssetProvider(
        webPath: String,
        mimeType: String,
        textEncodingName: String? = "utf-8",
        loader: @escaping @Sendable () -> Data?
    ) {
        guard Self.isValidExternalAssetWebPath(webPath) else { return }
        lock.lock()
        // App launch, prewarming, and new windows register the same immutable assets.
        // Keep an in-flight provider's identity until the path is explicitly cleared.
        if registeredExternalAssets[webPath] != nil {
            lock.unlock()
            return
        }
        registeredExternalAssets[webPath] = .lazy(
            id: UUID(),
            mimeType: mimeType,
            textEncodingName: textEncodingName,
            loader: loader
        )
        lock.unlock()
    }

    func prewarmExternalViewerAsset(forWebPath webPath: String) {
        _ = externalViewerAsset(forWebPath: webPath)
    }

    func setExternalViewerAsset(_ asset: CachedAsset?, forWebPath webPath: String) {
        guard Self.isValidExternalAssetWebPath(webPath) else { return }
        lock.lock()
        registeredExternalAssets[webPath] = asset.map(ExternalAssetEntry.loaded)
        lock.unlock()
    }

    func externalViewerAsset(forWebPath webPath: String) -> CachedAsset? {
        guard Self.isValidExternalAssetWebPath(webPath) else { return nil }
        lock.lock()
        let entry = registeredExternalAssets[webPath]
        lock.unlock()
        switch entry {
        case .loaded(let asset):
            return asset
        case .lazy(let id, let mimeType, let textEncodingName, let loader):
            guard let data = loader() else { return nil }
            let resolved = CachedAsset(data: data, mimeType: mimeType, textEncodingName: textEncodingName)
            lock.lock()
            defer { lock.unlock() }
            // The provider runs outside the lock and may be replaced or cleared during I/O.
            switch registeredExternalAssets[webPath] {
            case .lazy(let currentID, _, _, _) where currentID == id:
                registeredExternalAssets[webPath] = .loaded(resolved)
                return resolved
            case .loaded(let existing):
                return existing
            default:
                return nil
            }
        case nil:
            return nil
        }
    }

    func cachedExternalViewerAsset(forWebPath webPath: String) -> CachedAsset? {
        guard Self.isValidExternalAssetWebPath(webPath) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if case .loaded(let asset) = registeredExternalAssets[webPath] {
            return asset
        }
        return nil
    }

    func cachedExternalViewerAsset(forWebURL url: URL) -> CachedAsset? {
        guard Self.hasValidViewerAssetOrigin(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return cachedExternalViewerAsset(forWebPath: components.percentEncodedPath)
    }

    func externalViewerAsset(forWebURL url: URL) -> CachedAsset? {
        guard Self.hasValidViewerAssetOrigin(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return externalViewerAsset(forWebPath: components.percentEncodedPath)
    }

    func registerReaderStylesheetData(_ data: Data) {
        registerExternalViewerAsset(
            webPath: Self.readerStylesheetWebPath,
            data: data,
            mimeType: "text/css",
            textEncodingName: "utf-8"
        )
    }

    func setReaderStylesheetAsset(_ asset: CachedAsset?) {
        setExternalViewerAsset(asset, forWebPath: Self.readerStylesheetWebPath)
    }

    func readerStylesheetAsset() -> CachedAsset? {
        externalViewerAsset(forWebPath: Self.readerStylesheetWebPath)
    }

    func readerEbookScriptAsset() -> CachedAsset? {
        externalViewerAsset(forWebPath: Self.readerEbookScriptWebPath)
    }

    func readerVerticalWritingScriptAsset() -> CachedAsset? {
        externalViewerAsset(forWebPath: Self.readerVerticalWritingScriptWebPath)
    }

    static func hasCurrentSessionAssetToken(_ url: URL) -> Bool {
        guard hasValidViewerAssetOrigin(url),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        return items.contains(where: { $0.name == "v" && $0.value == sessionAssetToken })
    }

    func cachedAsset(forWebPath webPath: String) -> CachedAsset? {
        guard let relativePath = Self.validatedRelativeAssetPath(fromWebPath: webPath) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return assetByRelativePath[relativePath]
    }

    func cachedAsset(forWebURL url: URL) -> CachedAsset? {
        if let registered = cachedExternalViewerAsset(forWebURL: url) {
            return registered
        }
        guard let relativePath = Self.validatedRelativeAssetPath(from: url) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return assetByRelativePath[relativePath]
    }

    func asset(forWebURL url: URL) throws -> CachedAsset? {
        if let registered = externalViewerAsset(forWebURL: url) {
            return registered
        }
        guard let relativePath = Self.validatedRelativeAssetPath(from: url) else {
            return nil
        }
        lock.lock()
        if let hit = assetByRelativePath[relativePath] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let fileURL = Self.bundleURL(forValidatedRelativePath: relativePath),
              let mimeType = Self.mimeType(ofFileAtUrl: fileURL) else {
            return nil
        }
        let data = try loadData(for: fileURL)
        let entry = CachedAsset(
            data: data,
            mimeType: mimeType,
            textEncodingName: mimeType.hasPrefix("text/") ? "utf-8" : nil
        )
        lock.lock()
        assetByRelativePath[relativePath] = entry
        lock.unlock()
        return entry
    }

    func cachedViewerHTMLAsset() -> CachedAsset? {
        lock.lock()
        defer { lock.unlock() }
        return cachedViewerHTML
    }

    func viewerHTMLAsset() throws -> CachedAsset? {
        if let hit = cachedViewerHTMLAsset() {
            return hit
        }
        guard let path = Self.viewerHTMLPath() else { return nil }
        let rawData = try loadData(for: URL(fileURLWithPath: path))
        let unrevisionedRef = #""/load/viewer-assets/foliate-js/ebook-viewer.bundle.js""#
        let revisionedRef = #""/load/viewer-assets/foliate-js/ebook-viewer.bundle.js?v=\#(Self.sessionAssetToken)""#
        let data: Data
        if let html = String(data: rawData, encoding: .utf8),
           html.contains(unrevisionedRef),
           let revisedData = html.replacingOccurrences(of: unrevisionedRef, with: revisionedRef).data(using: .utf8) {
            data = revisedData
        } else {
            data = rawData
        }
        let entry = CachedAsset(data: data, mimeType: "text/html", textEncodingName: "utf-8")
        lock.lock()
        cachedViewerHTML = entry
        lock.unlock()
        return entry
    }

    func data(for fileURL: URL) throws -> Data {
        try loadData(for: fileURL)
    }

    private func loadData(for fileURL: URL) throws -> Data {
        lock.lock()
        if let cached = dataByURL[fileURL] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        // Callers provide Bundle.module URLs, so normalization only adds filesystem
        // metadata I/O before an otherwise in-memory cache hit.
        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        lock.lock()
        dataByURL[fileURL] = data
        lock.unlock()
        return data
    }

    private static func hasValidViewerAssetOrigin(_ url: URL) -> Bool {
        url.scheme == "ebook"
            && url.host == "ebook"
            && url.port == nil
            && url.user == nil
            && url.password == nil
    }

    static func isValidExternalAssetWebPath(_ webPath: String) -> Bool {
        guard webPath.hasPrefix(viewerAssetsPrefix),
              !webPath.contains("?"),
              !webPath.contains("#") else {
            return false
        }
        let suffix = String(webPath.dropFirst(viewerAssetsPrefix.count))
        guard !suffix.isEmpty,
              ebookURLStringHasValidPercentEncoding(suffix) else {
            return false
        }
        let segments = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for segment in segments {
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains("/"),
                  !segment.contains("\\"),
                  !segment.contains(".."),
                  !segment.contains("\0") else {
                return false
            }
        }
        return true
    }

    static func isValidReaderStylesheetWebURL(_ url: URL) -> Bool {
        guard hasValidViewerAssetOrigin(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return components.percentEncodedPath == readerStylesheetWebPath
    }

    static func validatedRelativeAssetPath(from url: URL) -> String? {
        guard hasValidViewerAssetOrigin(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return validatedRelativeAssetPath(fromRawPath: components.percentEncodedPath)
    }

    static func validatedRelativeAssetPath(fromWebPath webPath: String) -> String? {
        guard webPath.hasPrefix(viewerAssetsPrefix) else { return nil }
        let suffix = String(webPath.dropFirst(viewerAssetsPrefix.count))
        guard !suffix.isEmpty else { return nil }
        let segments = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return validateDecodedSegments(segments)
    }

    private static func validatedRelativeAssetPath(fromRawPath rawPath: String) -> String? {
        guard rawPath.hasPrefix(viewerAssetsPrefix) else { return nil }
        let rawSuffix = String(rawPath.dropFirst(viewerAssetsPrefix.count))
        guard !rawSuffix.isEmpty,
              ebookURLStringHasValidPercentEncoding(rawSuffix) else {
            return nil
        }
        let rawSegments = rawSuffix.split(separator: "/", omittingEmptySubsequences: false)
        var decodedSegments = [String]()
        decodedSegments.reserveCapacity(rawSegments.count)
        for rawSegment in rawSegments {
            guard !rawSegment.isEmpty,
                  !rawSegment.contains("\\"),
                  let decoded = String(rawSegment).removingPercentEncoding else {
                return nil
            }
            decodedSegments.append(decoded)
        }
        return validateDecodedSegments(decodedSegments)
    }

    private static func validateDecodedSegments(_ segments: [String]) -> String? {
        guard segments.count >= 2, segments.first == "foliate-js" else {
            return nil
        }
        for segment in segments {
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains("/"),
                  !segment.contains("\\"),
                  !segment.contains(".."),
                  !segment.contains("\0") else {
                return nil
            }
        }
        return segments.joined(separator: "/")
    }

    private static func viewerAssetsRootURLs() -> [URL] {
        guard let resourceURL = Bundle.module.resourceURL else { return [] }
        return [
            "foliate-js",
            "Resources/foliate-js",
            "Resources/Resources/foliate-js",
        ].compactMap { subpath in
            let rootURL = resourceURL
                .appendingPathComponent(subpath, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return nil
            }
            return rootURL
        }
    }

    private static func bundleURL(forValidatedRelativePath relativePath: String) -> URL? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, components.first == "foliate-js" else {
            return nil
        }
        let subSegments = components.dropFirst()
        for rootURL in viewerAssetsRootURLs() {
            var candidateURL = rootURL
            for segment in subSegments {
                candidateURL.appendPathComponent(String(segment), isDirectory: false)
            }
            let resolvedURL = candidateURL.standardizedFileURL.resolvingSymlinksInPath()
            let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
            guard resolvedURL.path.hasPrefix(rootPrefix),
                  resolvedURL.path.count > rootPrefix.count else {
                continue
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                continue
            }
            return resolvedURL
        }
        return nil
    }

    static func bundleURLFromWebURL(_ url: URL) -> URL? {
        guard let relativePath = validatedRelativeAssetPath(from: url) else {
            return nil
        }
        return bundleURL(forValidatedRelativePath: relativePath)
    }

    static func viewerHTMLPath() -> String? {
        let directories = [
            "foliate-js",
            "Resources/foliate-js",
            "Resources/Resources/foliate-js",
        ]
        for resourceName in ["ebook-viewer.bundle", "ebook-viewer"] {
            if let found = directories.lazy.compactMap({ directory in
                Bundle.module.path(forResource: resourceName, ofType: "html", inDirectory: directory)
            }).first {
                return found
            }
        }
        return nil
    }

    static func mimeType(ofFileAtUrl url: URL) -> String? {
        UTType(filenameExtension: url.lakePathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
