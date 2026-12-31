import Foundation
import SwiftUIDownloads

/// Storage names are not book identity. A remote locator owns its download slot;
/// content deduplication remains the responsibility of ReaderFileImportStorage.
enum ReaderFileStoragePaths {
    static let downloadsDirectory = "manabi-downloads-v1"

    static func downloadIdentity(for url: URL) -> String {
        // Fragments are not sent in a resource request. Keep the query and its
        // escaping byte-for-byte: they can select different books or signatures.
        let absolute = url.absoluteURL.absoluteString
        guard let fragment = absolute.firstIndex(of: "#") else { return absolute }
        return String(absolute[..<fragment])
    }

    static func isDeclaredEPUB(_ mediaType: String?) -> Bool {
        let baseMediaType = mediaType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return baseMediaType == "application/epub+zip"
    }

    static func downloadFilename(for url: URL, mediaType: String? = nil) throws -> String {
        // Split the encoded path first instead of relying on lastPathComponent's
        // platform-specific handling of escaped separators during validation.
        // Decode only this component, once, so literal "%2F" (encoded "%252F")
        // remains a safe filename rather than becoming a path separator.
        guard let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let declaredEPUB = isDeclaredEPUB(mediaType)
        let encodedName = encodedPath.split(separator: "/", omittingEmptySubsequences: false).last
        guard let encodedName, let name = String(encodedName).removingPercentEncoding else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if name.isEmpty {
            // An opaque EPUB endpoint can select the book even when its path
            // has no usable basename. The exact URL still owns the slot.
            if declaredEPUB { return "download.epub" }
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        // The declared format supplies the local extension for endpoints such
        // as download.php while preserving the original request.
        let filename = declaredEPUB && (name as NSString).pathExtension.lowercased() != "epub"
            ? name + ".epub" : name
        guard filename.utf8.count <= 255 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return filename
    }

    static func isManagedDownloadPath(_ relativePath: String) -> Bool {
        let slot = Array(relativePath.split(separator: "/").suffix(3))
        guard slot.count == 3, slot[0] == downloadsDirectory else { return false }
        let digest = slot[1].utf8
        return digest.count == 64 && digest.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func isDownloadArtifact(_ fileURL: URL) -> Bool {
        DownloadStagingPaths.isDownloadArtifact(fileURL)
    }
}
