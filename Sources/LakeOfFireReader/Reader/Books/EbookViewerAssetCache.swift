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

    private let lock = NSLock()
    private var dataByURL = [URL: Data]()
    private var assetByWebPath = [String: CachedAsset]()
    private var cachedViewerHTML: CachedAsset?
    private var didStartPrewarm = false

    func cachedAsset(forWebPath webPath: String) -> CachedAsset? {
        lock.lock()
        defer { lock.unlock() }
        return assetByWebPath[webPath]
    }

    func asset(forWebURL url: URL) throws -> CachedAsset? {
        let webPath = url.path
        if let hit = cachedAsset(forWebPath: webPath) {
            return hit
        }
        guard let fileURL = Self.bundleURLFromWebURL(url),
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
        assetByWebPath[webPath] = entry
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

    static func bundleURLFromWebURL(_ url: URL) -> URL? {
        guard url.path.hasPrefix("/load/viewer-assets/") else { return nil }
        let assetName = url.deletingPathExtension().lastPathComponent
        let assetExtension = url.lakePathExtension
        let assetDirectory = url.deletingLastPathComponent().path.deletingPrefix("/load/viewer-assets/")
        return [
            assetDirectory,
            "Resources/\(assetDirectory)",
            "Resources/Resources/\(assetDirectory)",
        ].lazy.compactMap { subdirectory in
            Bundle.module.url(
                forResource: assetName,
                withExtension: assetExtension,
                subdirectory: subdirectory
            )
        }.first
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

fileprivate extension String {
    func deletingPrefix(_ prefix: String) -> String {
        guard self.hasPrefix(prefix) else { return self }
        return String(self.dropFirst(prefix.count))
    }
}
