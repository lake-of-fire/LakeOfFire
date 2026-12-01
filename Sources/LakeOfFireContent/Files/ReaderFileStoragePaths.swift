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

    static func downloadFilename(for url: URL, mediaType: String? = nil) throws -> String {
        // Split the encoded path first instead of relying on lastPathComponent's
        // platform-specific handling of escaped separators during validation.
        // Decode only this component, once, so literal "%2F" (encoded "%252F")
        // remains a safe filename rather than becoming a path separator.
        guard let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath,
              let encodedName = encodedPath.split(separator: "/", omittingEmptySubsequences: false).last,
              let name = String(encodedName).removingPercentEncoding else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let baseMediaType = mediaType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let isDeclaredEPUB = baseMediaType == "application/epub+zip"
        let filenameStem = name.isEmpty && isDeclaredEPUB ? "download" : name
        guard !filenameStem.isEmpty, filenameStem != ".", filenameStem != "..",
              !filenameStem.contains("/"), !filenameStem.contains("\\"),
              !filenameStem.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        // Catalog endpoints can be extensionless or named download.php. The
        // declared EPUB type supplies the local format without changing the request.
        // Root-linked EPUBs have no last path component, so give their slot a
        // stable local name while keeping the signed source URL as its identity.
        let filename = isDeclaredEPUB
            && (filenameStem as NSString).pathExtension.lowercased() != "epub"
            ? filenameStem + ".epub" : filenameStem
        guard filename.utf8.count <= 255 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return filename
    }

    static func isDownloadArtifact(_ fileURL: URL) -> Bool {
        DownloadStagingPaths.isDownloadArtifact(fileURL)
    }
}
