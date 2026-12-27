import CryptoKit
import Foundation
import SwiftCloudDrive
import SwiftUtilities
import LakeOfFireCore

/// Installs without overwriting an existing item. Content identity, not URL inequality,
/// decides whether an existing destination can be reused.
@MainActor
enum ReaderFileImportStorage {
    private nonisolated static let streamChunkSize = 64 * 1024
    nonisolated static let maxAPFSFilenameUTF8Bytes = 255

    private final class ImportReadCoordination: @unchecked Sendable {
        private static let coordinationQueue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "LakeOfFire.ReaderFileImportStorage.coordination"
            queue.qualityOfService = .utility
            queue.maxConcurrentOperationCount = 4
            return queue
        }()

        private let lock = NSLock()
        private var cancelled = false
        private var activeCoordinator: NSFileCoordinator?

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            let coordinator: NSFileCoordinator? = lock.withLock {
                cancelled = true
                return activeCoordinator
            }
            coordinator?.cancel()
        }

        func checkCancellation() throws {
            if isCancelled {
                throw CancellationError()
            }
            try Task.checkCancellation()
        }

        private func coordinateReading<T: Sendable>(
            urls: [URL],
            _ body: @escaping @Sendable ([URL]) throws -> T
        ) async throws -> T {
            try checkCancellation()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let intents = urls.map { NSFileAccessIntent.readingIntent(with: $0, options: []) }
                    let coordinator = NSFileCoordinator(filePresenter: nil)
                    let alreadyCancelled: Bool = lock.withLock {
                        if cancelled {
                            return true
                        }
                        activeCoordinator = coordinator
                        return false
                    }
                    if alreadyCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    coordinator.coordinate(with: intents, queue: Self.coordinationQueue) { coordinationError in
                        self.lock.withLock {
                            if self.activeCoordinator === coordinator {
                                self.activeCoordinator = nil
                            }
                        }
                        if let coordinationError {
                            if self.isCancelled {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(throwing: coordinationError)
                            }
                            return
                        }
                        do {
                            try self.checkCancellation()
                            let coordinatedURLs = intents.map(\.url)
                            let value = try body(coordinatedURLs)
                            try self.checkCancellation()
                            continuation.resume(returning: value)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                    // Re-check cancellation after registering and starting coordination so a
                    // cancellation racing the window before `coordinate(with:queue:)` still cancels.
                    if isCancelled {
                        coordinator.cancel()
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func coordinateReading<T: Sendable>(
            at url: URL,
            _ body: @escaping @Sendable (URL) throws -> T
        ) async throws -> T {
            try await coordinateReading(urls: [url]) { coordinatedURLs in
                try body(coordinatedURLs[0])
            }
        }

        func coordinateReading<T: Sendable>(
            at lhs: URL,
            and rhs: URL,
            _ body: @escaping @Sendable (URL, URL) throws -> T
        ) async throws -> T {
            try await coordinateReading(urls: [lhs, rhs]) { coordinatedURLs in
                try body(coordinatedURLs[0], coordinatedURLs[1])
            }
        }
    }

    nonisolated static func collisionFilename(
        baseName: String,
        collisionHash: String,
        collision: Int,
        ext: String
    ) -> String {
        let suffix = collision == 1 ? "" : "-\(collision)"
        let decoratedSuffix = " (\(collisionHash)\(suffix))\(ext)"
        if baseName.utf8.count + decoratedSuffix.utf8.count <= maxAPFSFilenameUTF8Bytes {
            return baseName + decoratedSuffix
        }

        let compactSuffix = "(\(collisionHash)\(suffix))\(ext)"
        let maxBaseBytes = maxAPFSFilenameUTF8Bytes - decoratedSuffix.utf8.count
        if maxBaseBytes > 0 {
            let truncatedBase = truncateToUTF8ByteLimit(baseName, maxBytes: maxBaseBytes)
            if !truncatedBase.isEmpty {
                return truncatedBase + decoratedSuffix
            }
        }

        if compactSuffix.utf8.count <= maxAPFSFilenameUTF8Bytes {
            return compactSuffix
        }

        let tag = "(\(collisionHash)\(suffix))"
        let remainingForExt = max(0, maxAPFSFilenameUTF8Bytes - tag.utf8.count)
        let truncatedExt = truncateToUTF8ByteLimit(ext, maxBytes: remainingForExt)
        let combined = tag + truncatedExt
        return combined.utf8.count <= maxAPFSFilenameUTF8Bytes
            ? combined
            : truncateToUTF8ByteLimit(combined, maxBytes: maxAPFSFilenameUTF8Bytes)
    }

    private nonisolated static func truncateToUTF8ByteLimit(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var byteCount = 0
        for character in string {
            let charBytes = String(character).utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            result.append(character)
            byteCount += charBytes
        }
        return result
    }

    private nonisolated static func readChunk(
        from handle: FileHandle,
        upTo maxCount: Int,
        checkCancellation: () throws -> Void
    ) throws -> Data {
        var buffer = Data()
        while buffer.count < maxCount {
            try checkCancellation()
            guard let chunk = try handle.read(upToCount: maxCount - buffer.count), !chunk.isEmpty else {
                break
            }
            if buffer.isEmpty {
                buffer = chunk
            } else {
                buffer.append(chunk)
            }
        }
        return buffer
    }

    private struct SourceIdentity: Sendable {
        let digest: Data
        let legacyHash: UInt32
    }

    private nonisolated static func fileIdentity(at url: URL) async throws -> SourceIdentity {
        let coordination = ImportReadCoordination()
        return try await coordination.coordinateReading(at: url) { coordinatedURL in
            let handle = try FileHandle(forReadingFrom: coordinatedURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            // Older Reader versions formatted stableHash(data:) with %X (the
            // low 32 bits). Carry just those bits across chunks for legacy names.
            var legacy: UInt32 = 5381
            while true {
                try coordination.checkCancellation()
                let chunk = try autoreleasepool { try handle.read(upToCount: streamChunkSize) }
                guard let chunk, !chunk.isEmpty else { break }
                hasher.update(data: chunk)
                chunk.withUnsafeBytes { bytes in
                    for byte in bytes { legacy = legacy &* 127 &+ UInt32(byte) }
                }
            }
            return SourceIdentity(digest: Data(hasher.finalize()), legacyHash: legacy)
        }
    }

    private nonisolated static func streamingFilesEqual(at lhs: URL, and rhs: URL) async throws -> Bool {
        let coordination = ImportReadCoordination()
        return try await coordination.coordinateReading(at: lhs, and: rhs) { coordinatedLHS, coordinatedRHS in
            // Compare size and contents under the same coordinated read. File
            // providers may move an item or change its size between accesses.
            if let lhsSize = try coordinatedLHS.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               let rhsSize = try coordinatedRHS.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               lhsSize != rhsSize { return false }
            let lhsHandle = try FileHandle(forReadingFrom: coordinatedLHS)
            defer { try? lhsHandle.close() }
            let rhsHandle = try FileHandle(forReadingFrom: coordinatedRHS)
            defer { try? rhsHandle.close() }
            while true {
                let match: Bool? = try autoreleasepool {
                    let a = try readChunk(from: lhsHandle, upTo: streamChunkSize,
                                          checkCancellation: coordination.checkCancellation)
                    let b = try readChunk(from: rhsHandle, upTo: streamChunkSize,
                                          checkCancellation: coordination.checkCancellation)
                    guard a == b else { return false }
                    return a.isEmpty ? true : nil
                }
                if let match { return match }
            }
        }
    }

    static func install(fileURL: URL, targetDirectory: RootRelativePath, drive: CloudDrive) async throws -> RootRelativePath {
        // The managed library owns real file/directory entries. Importing a
        // symlink would retain authority over data outside the selected drive.
        guard (try? FileManager.default.destinationOfSymbolicLink(
            atPath: fileURL.path
        )) == nil else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }

        let sourceValues = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
        guard let sourceIsDirectory = sourceValues.isDirectory else {
            throw CocoaError(.fileReadUnknown)
        }
        var identity: SourceIdentity?
        var collisionHash: String?
        var collision = 0
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.lakePathExtension.isEmpty ? "" : "." + fileURL.lakePathExtension
        var candidate = targetDirectory.appending(fileURL.lastPathComponent)
        // Validate the parent before inspecting an occupied leaf. A leaf link
        // is a name collision, while a parent link must never escape the drive.
        let validatedTargetDirectory = try targetDirectory.directoryURL(forRoot: drive.rootDirectory)

        func sourceIdentity() async throws -> SourceIdentity {
            if let identity { return identity }
            let result: SourceIdentity
            if sourceIsDirectory {
                let work = Task.detached(priority: .utility) {
                    try fileURL.packageManifestDigest()
                }
                let digest = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                result = SourceIdentity(digest: digest, legacyHash: UInt32(truncatingIfNeeded: stableHash(data: digest)))
            } else {
                result = try await fileIdentity(at: fileURL)
            }
            try Task.checkCancellation()
            identity = result
            return result
        }

        func existingMatches(_ path: RootRelativePath, at destination: URL) async throws -> Bool {
            if destination.standardizedFileURL == fileURL.standardizedFileURL { return true }

            // Never satisfy managed-library identity by following a link to an
            // unrelated target. Leave the link untouched and collision-resolve
            // the imported item beside it.
            if (try? FileManager.default.destinationOfSymbolicLink(
                atPath: destination.path
            )) != nil {
                return false
            }

            let destinationIsDirectory = try await drive.directoryExists(at: path)
            if destinationIsDirectory != sourceIsDirectory { return false }

            if sourceIsDirectory {
                let source = try await sourceIdentity().digest
                let work = Task.detached(priority: .utility) {
                    try destination.packageManifestDigest()
                }
                let digest = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                return digest == source
            }

            return try await streamingFilesEqual(at: fileURL, and: destination)
        }

        // Old installations can already have one or more numbered names.
        // Probe that chain only for reuse. New copies always use the current tag.
        var pendingCurrentHash: String?
        while true {
            try Task.checkCancellation()
            let lexicalDestination = validatedTargetDirectory.appendingPathComponent(
                (candidate.path as NSString).lastPathComponent
            )
            let occupiedBySymlink = (try? FileManager.default.destinationOfSymbolicLink(
                atPath: lexicalDestination.path
            )) != nil
            // Do not ask the strict drive resolver to follow an occupied leaf
            // link. Keep it intact and choose the next collision-free name.
            if !occupiedBySymlink {
                let destination = try candidate.fileURL(forRoot: drive.rootDirectory)
                let fileExists = try await drive.fileExists(at: candidate)
                let directoryExists = try await drive.directoryExists(at: candidate)
                let exists = fileExists || directoryExists
                if exists {
                    if try await existingMatches(candidate, at: destination) { return candidate }
                } else if let currentHash = pendingCurrentHash {
                    pendingCurrentHash = nil
                    collisionHash = currentHash
                    collision = 0
                } else {
                    do {
                        try Task.checkCancellation()
                        try await drive.upload(from: fileURL, to: candidate)
                        return candidate
                    } catch {
                        // A concurrent import may have installed the same name after our check.
                        // Only an existing-destination error is retried; never swallow I/O failure.
                        let nsError = error as NSError
                        guard nsError.domain == NSCocoaErrorDomain,
                              nsError.code == CocoaError.fileWriteFileExists.rawValue else { throw error }
                        if try await existingMatches(candidate, at: destination) { return candidate }
                    }
                }
            }
            if collisionHash == nil {
                let source = try await sourceIdentity()
                let currentHash = source.digest.prefix(3).map { String(format: "%02X", $0) }.joined()
                let legacyHash = String(String(format: "%02X", source.legacyHash).prefix(6))
                pendingCurrentHash = legacyHash == currentHash ? nil : currentHash
                collisionHash = legacyHash
            }
            guard collision < Int.max else { throw CocoaError(.fileWriteFileExists) }
            collision += 1
            candidate = targetDirectory.appending(
                Self.collisionFilename(
                    baseName: baseName,
                    collisionHash: collisionHash ?? "",
                    collision: collision,
                    ext: ext
                )
            )
        }
    }
}
