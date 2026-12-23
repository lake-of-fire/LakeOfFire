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

    private let lock = NSLock()
    private var dataByURL = [URL: Data]()
    private var assetByRelativePath = [String: CachedAsset]()
    private var cachedViewerHTML: CachedAsset?
    private var didStartPrewarm = false

    func cachedAsset(forWebPath webPath: String) -> CachedAsset? {
        guard let relativePath = Self.validatedRelativeAssetPath(fromWebPath: webPath) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return assetByRelativePath[relativePath]
    }

    func cachedAsset(forWebURL url: URL) -> CachedAsset? {
        guard let relativePath = Self.validatedRelativeAssetPath(from: url) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return assetByRelativePath[relativePath]
    }

    func asset(forWebURL url: URL) throws -> CachedAsset? {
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
        let data = try loadData(for: URL(fileURLWithPath: path))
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

    func prewarmAllIfNeeded() {
        lock.lock()
        guard !didStartPrewarm else {
            lock.unlock()
            return
        }
        didStartPrewarm = true
        lock.unlock()

        Task.detached(priority: .userInitiated) {
            _ = try? EbookViewerAssetCache.shared.viewerHTMLAsset()
            for relativePath in EbookViewerAssetCache.prewarmModuleRelativePaths {
                let webPath = "/load/viewer-assets/\(relativePath)"
                if let url = URL(string: "ebook://ebook\(webPath)") {
                    _ = try? EbookViewerAssetCache.shared.asset(forWebURL: url)
                }
            }
        }
    }

    static func validatedRelativeAssetPath(from url: URL) -> String? {
        guard url.scheme == "ebook",
              url.host == "ebook",
              url.port == nil,
              url.user == nil,
              url.password == nil,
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
        [
            "foliate-js",
            "Resources/foliate-js",
            "Resources/Resources/foliate-js",
        ].lazy.compactMap { directory in
            Bundle.module.path(forResource: "ebook-viewer", ofType: "html", inDirectory: directory)
        }.first
    }

    static func mimeType(ofFileAtUrl url: URL) -> String? {
        UTType(filenameExtension: url.lakePathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
