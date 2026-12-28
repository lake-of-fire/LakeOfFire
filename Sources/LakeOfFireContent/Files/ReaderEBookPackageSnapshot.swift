import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ReaderEBookPackageSnapshotError: Error, Equatable, Sendable {
    case invalidSource
    case unsupportedSource
    case coordinationUnavailable
    case coordinationDidNotRead
    case limitExceeded
    case sourceChanged
    case unavailable
}

/// Owns the bytes of one open document, not its current pathname or its reading
/// state. Retain this value for as long as any parser/viewer/entry source reads
/// packageURL. There is deliberately no close() that can invalidate another
/// consumer's retained reference. The last owner removes only its private copy.
public final class ReaderEBookPackageSnapshot: Sendable {
    public let packageURL: URL
    public let observationToken: String
    /// True when Foundation dynamically zipped an unpacked directory EPUB.
    /// Synthesized ZIP bytes do not match a standalone `.epub` file's `partialMD5`.
    public let isSynthesizedDirectoryArchive: Bool
    private let directory: URL
    private let retainedFile: FileObservation

    private init(
        directory: URL,
        packageURL: URL,
        retainedFile: FileObservation,
        isSynthesizedDirectoryArchive: Bool = false
    ) {
        self.directory = directory
        self.packageURL = packageURL
        self.retainedFile = retainedFile
        self.isSynthesizedDirectoryArchive = isSynthesizedDirectoryArchive
        observationToken = UUID().uuidString.lowercased()
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// File coordination may wait for a provider download. Do not call this to
    /// enumerate an entire cloud library: automatic discovery must pass only
    /// already-readable items. User-requested opening can follow normal download
    /// admission. Cancellation also cancels the pending coordination request.
    ///
    /// forUploading is used for its documented snapshot semantics, NOT to upload
    /// anything. A coordinated directory read alone does not exclude child-file
    /// writers. Foundation supplies a temporary ZIP for directory packages; the
    /// private copy is completed inside its accessor, before Foundation unlinks it.
    /// Always use packageURL for parsing AND viewing, not the original live URL.
    public static func capture(
        at sourceURL: URL,
        maximumBytes: Int64 = 8 * 1024 * 1024 * 1024
    ) async throws -> ReaderEBookPackageSnapshot {
        guard sourceURL.isFileURL, sourceURL.baseURL == nil, maximumBytes >= 0 else {
            throw ReaderEBookPackageSnapshotError.invalidSource
        }
        try Task.checkCancellation()
#if canImport(Darwin)
        let coordination = SnapshotCoordination()
        let worker = Task.detached(priority: .userInitiated) {
            try coordination.capture(at: sourceURL, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            let snapshot = try await worker.value
            try Task.checkCancellation()
            return snapshot
        } onCancel: {
            worker.cancel()
            coordination.cancel()
        }
#else
        throw ReaderEBookPackageSnapshotError.coordinationUnavailable
#endif
    }

    /// A live owner and its exact token must accompany every file observation.
    /// This validates the private observation, not the current contents of the
    /// original URL. A reader remains on its captured revision after an external
    /// edit; opening the edited source creates a new observation and binding.
    public func validateObservation(_ token: String) throws {
        try Task.checkCancellation()
        guard token.utf8.elementsEqual(observationToken.utf8) else {
            throw ReaderEBookPackageSnapshotError.unavailable
        }
        let input = try Self.openRegularFile(packageURL)
        defer { try? input.close() }
        guard try Self.fileObservation(input.fileDescriptor) == retainedFile else {
            throw ReaderEBookPackageSnapshotError.unavailable
        }
    }

    /// Runs `body` with the retained snapshot archive URL, verifying the private
    /// file observation both before and after access.
    public func withValidatedPackageURL<T>(_ body: (URL) throws -> T) throws -> T {
        try validateObservation(observationToken)
        let result = try body(packageURL)
        try validateObservation(observationToken)
        return result
    }

    /// Internal seam: the production accessor supplies a Foundation-owned stable
    /// file here. Tests may supply an immutable fixture. This is NOT a replacement
    /// for coordination when reading a live user file or an unpacked directory.
    static func retainCoordinatedFile(
        at coordinatedURL: URL,
        maximumBytes: Int64,
        temporaryParent: URL = FileManager.default.temporaryDirectory,
        allowAPFSClone: Bool = true,
        isSynthesizedDirectoryArchive: Bool = false,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ReaderEBookPackageSnapshot {
        guard coordinatedURL.isFileURL, coordinatedURL.baseURL == nil,
              temporaryParent.isFileURL, maximumBytes >= 0 else {
            throw ReaderEBookPackageSnapshotError.invalidSource
        }
        try checkCancellation()
        let input = try openRegularFile(coordinatedURL)
        defer { try? input.close() }
        let original = try fileObservation(input.fileDescriptor)
        guard original.size <= maximumBytes else {
            throw ReaderEBookPackageSnapshotError.limitExceeded
        }
        let directory = temporaryParent.appendingPathComponent(
            "manabi-epub-snapshot-" + UUID().uuidString.lowercased(), isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory,
            withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: directory) } }
        let outputURL = directory.appendingPathComponent("package.epub", isDirectory: false)
        var usedAPFSClone = false
#if canImport(Darwin)
        var sourceStat = stat()
        let nonCloneableFlags = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
        let canClone = allowAPFSClone
            && fstat(input.fileDescriptor, &sourceStat) == 0
            && sourceStat.st_uid == geteuid()
            && (sourceStat.st_flags & nonCloneableFlags) == 0
        if canClone {
            try checkCancellation()
            let dirFD = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            if dirFD >= 0 {
                defer { close(dirFD) }
                let cloneResult = fclonefileat(input.fileDescriptor, dirFD, "package.epub", UInt32(CLONE_NOFOLLOW))
                if cloneResult == 0 {
                    do {
                        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: outputURL.path)
                        usedAPFSClone = true
                    } catch {
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                }
            }
        }
#endif
        if !usedAPFSClone {
            let fd = outputURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else {
                    errno = EINVAL
                    return -1
                }
                return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            }
            guard fd >= 0 else { throw posixError() }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            var copied: Int64 = 0
            while let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
                try checkCancellation()
                guard Int64(chunk.count) <= maximumBytes - copied else {
                    throw ReaderEBookPackageSnapshotError.limitExceeded
                }
                guard Int64(chunk.count) <= original.size - copied else {
                    throw ReaderEBookPackageSnapshotError.sourceChanged
                }
                try output.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            try checkCancellation()
            guard copied == original.size, try fileObservation(input.fileDescriptor) == original else {
                throw ReaderEBookPackageSnapshotError.sourceChanged
            }
            try output.close()
        } else {
            try checkCancellation()
            guard try fileObservation(input.fileDescriptor) == original else {
                throw ReaderEBookPackageSnapshotError.sourceChanged
            }
        }
        // Readers get a private read-only file, never a hard link to provider data.
        if !usedAPFSClone {
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: outputURL.path)
        }
        let retained = try openRegularFile(outputURL)
        defer { try? retained.close() }
        let retainedObservation = try fileObservation(retained.fileDescriptor)
        guard retainedObservation.size == original.size,
              retainedObservation.inode != original.inode || retainedObservation.device != original.device else {
            throw ReaderEBookPackageSnapshotError.sourceChanged
        }
        let result = ReaderEBookPackageSnapshot(
            directory: directory,
            packageURL: outputURL,
            retainedFile: retainedObservation,
            isSynthesizedDirectoryArchive: isSynthesizedDirectoryArchive
        )
        try checkCancellation()
        committed = true
        return result
    }

    /// Optimistic source validation for an in-memory fingerprint cache. This
    /// is not a content identity. Matching candidates are always snapshotted
    /// again; exclusion hints are revalidated at the final opening boundary.
    /// Directories are deliberately uncached: parent metadata cannot prove that
    /// their children stayed unchanged.
    public static func sourceVersionToken(at url: URL) throws -> String? {
        try Task.checkCancellation()
        guard url.isFileURL, url.baseURL == nil else {
            throw ReaderEBookPackageSnapshotError.invalidSource
        }
        var value = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &value)
        }
        guard status == 0 else { throw posixError() }
        let fileType = value.st_mode & mode_t(S_IFMT)
        if fileType == mode_t(S_IFLNK) {
            throw ReaderEBookPackageSnapshotError.unsupportedSource
        }
        if fileType == mode_t(S_IFDIR) {
            return nil
        }
        guard fileType == mode_t(S_IFREG), value.st_size >= 0 else {
            throw ReaderEBookPackageSnapshotError.unsupportedSource
        }
#if canImport(Darwin)
        let modified = value.st_mtimespec
        let changed = value.st_ctimespec
#else
        let modified = value.st_mtim
        let changed = value.st_ctim
#endif
        return [
            String(UInt64(truncatingIfNeeded: value.st_dev)),
            String(UInt64(truncatingIfNeeded: value.st_ino)),
            String(Int64(value.st_size)),
            String(Int64(modified.tv_sec)),
            String(Int64(modified.tv_nsec)),
            String(Int64(changed.tv_sec)),
            String(Int64(changed.tv_nsec)),
        ].joined(separator: ":")
    }

    /// Optimistic source validation for both regular EPUB files and unpacked
    /// directory packages. Unlike `sourceVersionToken(at:)` (which returns nil
    /// for directories because parent inode metadata alone cannot detect child
    /// edits), this computes a bounded recursive `lstat` digest over every
    /// descendant of a directory package so unchanged directory EPUBs can reuse
    /// revision hints safely without re-archiving and SHA-256 hashing all media
    /// on every cold open. Packages deeper than the digest can scan return nil
    /// so callers still use coordinated capture and validate the complete package.
    public static func candidateVersionToken(
        at url: URL,
        maximumEntries: Int = 65_534
    ) throws -> String? {
        if let fileToken = try sourceVersionToken(at: url) {
            return fileToken
        }
        try Task.checkCancellation()
        let rootFD = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard rootFD >= 0 else {
            if errno == ELOOP || errno == ENOTDIR {
                throw ReaderEBookPackageSnapshotError.unsupportedSource
            }
            throw posixError()
        }
        var rootStat = stat()
        guard fstat(rootFD, &rootStat) == 0 else {
            let err = posixError()
            _ = close(rootFD)
            throw err
        }
        guard (rootStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            _ = close(rootFD)
            throw ReaderEBookPackageSnapshotError.unsupportedSource
        }
        var hasher = SHA256()
        hasher.update(data: Data("manabi-epub-dirver-v3\0".utf8))
#if canImport(Darwin)
        let rootModified = rootStat.st_mtimespec
        let rootChanged = rootStat.st_ctimespec
#else
        let rootModified = rootStat.st_mtim
        let rootChanged = rootStat.st_ctim
#endif
        var rootFields = (
            UInt64(truncatingIfNeeded: rootStat.st_dev).bigEndian,
            UInt64(truncatingIfNeeded: rootStat.st_ino).bigEndian,
            Int64(rootModified.tv_sec).bigEndian,
            Int64(rootModified.tv_nsec).bigEndian,
            Int64(rootChanged.tv_sec).bigEndian,
            Int64(rootChanged.tv_nsec).bigEndian
        )
        withUnsafeBytes(of: &rootFields) { hasher.update(bufferPointer: $0) }
        var totalEntries = 0
        guard try hashDirectoryFD(
            rootFD,
            prefix: [],
            depth: 0,
            maximumEntries: maximumEntries,
            totalEntries: &totalEntries,
            hasher: &hasher
        ) else { return nil }
        var countBE = UInt64(totalEntries).bigEndian
        withUnsafeBytes(of: &countBE) { hasher.update(bufferPointer: $0) }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "dir3:\(hex)"
    }

    private static func hashDirectoryFD(
        _ dirFD: Int32,
        prefix: [UInt8],
        depth: Int,
        maximumEntries: Int,
        totalEntries: inout Int,
        hasher: inout SHA256
    ) throws -> Bool {
        guard depth < 64 else {
            _ = close(dirFD)
            return false
        }
        guard let dir = fdopendir(dirFD) else {
            let err = posixError()
            _ = close(dirFD)
            throw err
        }
        defer { closedir(dir) }

        var childNames = [[UInt8]]()
        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                if errno != 0 { throw posixError() }
                break
            }
            var entry = entryPtr.pointee
            let nameCapacity = MemoryLayout.size(ofValue: entry.d_name)
#if canImport(Darwin)
            let nameLength = Int(entry.d_namlen)
#endif
            let nameBytes: [UInt8] = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameCapacity) { cstr in
#if canImport(Darwin)
                    let len = nameLength
#else
                    let len = strlen(cstr)
#endif
                    return cstr.withMemoryRebound(to: UInt8.self, capacity: len) { u8 in
                        Array(UnsafeBufferPointer(start: u8, count: len))
                    }
                }
            }
            if nameBytes.count == 1 && nameBytes[0] == 0x2E { continue } // "."
            if nameBytes.count == 2 && nameBytes[0] == 0x2E && nameBytes[1] == 0x2E { continue } // ".."
            childNames.append(nameBytes)
        }

        childNames.sort { $0.lexicographicallyPrecedes($1) }

        var cNameBuffer = [CChar]()
        for nameBytes in childNames {
            try Task.checkCancellation()
            totalEntries += 1
            guard totalEntries <= maximumEntries else {
                throw ReaderEBookPackageSnapshotError.limitExceeded
            }

            cNameBuffer.removeAll(keepingCapacity: true)
            cNameBuffer.reserveCapacity(nameBytes.count + 1)
            for b in nameBytes { cNameBuffer.append(CChar(bitPattern: b)) }
            cNameBuffer.append(0)

            var st = stat()
            let rc = cNameBuffer.withUnsafeBufferPointer { buf in
                fstatat(dirFD, buf.baseAddress!, &st, AT_SYMLINK_NOFOLLOW)
            }
            guard rc == 0 else { throw posixError() }

            let fileType = st.st_mode & mode_t(S_IFMT)
            if fileType == mode_t(S_IFLNK) {
                throw ReaderEBookPackageSnapshotError.unsupportedSource
            }
            let isDir = fileType == mode_t(S_IFDIR)
            guard isDir || (fileType == mode_t(S_IFREG) && st.st_size >= 0) else {
                throw ReaderEBookPackageSnapshotError.unsupportedSource
            }

            var relPath = prefix
            relPath.append(contentsOf: nameBytes)
            var pathLenBE = UInt64(relPath.count).bigEndian
            withUnsafeBytes(of: &pathLenBE) { hasher.update(bufferPointer: $0) }
            relPath.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            var flags: UInt8 = isDir ? 1 : 0
            withUnsafeBytes(of: &flags) { hasher.update(bufferPointer: $0) }
#if canImport(Darwin)
            let modified = st.st_mtimespec
            let changed = st.st_ctimespec
#else
            let modified = st.st_mtim
            let changed = st.st_ctim
#endif
            var fields = (
                UInt64(truncatingIfNeeded: st.st_dev).bigEndian,
                UInt64(truncatingIfNeeded: st.st_ino).bigEndian,
                (isDir ? Int64(0) : Int64(st.st_size)).bigEndian,
                Int64(modified.tv_sec).bigEndian,
                Int64(modified.tv_nsec).bigEndian,
                Int64(changed.tv_sec).bigEndian,
                Int64(changed.tv_nsec).bigEndian
            )
            withUnsafeBytes(of: &fields) { hasher.update(bufferPointer: $0) }

            if isDir {
                let childFD = cNameBuffer.withUnsafeBufferPointer { buf in
                    openat(dirFD, buf.baseAddress!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard childFD >= 0 else {
                    if errno == ELOOP || errno == ENOTDIR {
                        throw ReaderEBookPackageSnapshotError.unsupportedSource
                    }
                    throw posixError()
                }
                var childPrefix = relPath
                childPrefix.append(0x2F) // '/'
                guard try hashDirectoryFD(
                    childFD,
                    prefix: childPrefix,
                    depth: depth + 1,
                    maximumEntries: maximumEntries,
                    totalEntries: &totalEntries,
                    hasher: &hasher
                ) else { return false }
            }
        }
        return true
    }

    private struct FileObservation: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
    }

    private static func fileObservation(_ fd: Int32) throws -> FileObservation {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw posixError() }
        guard value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), value.st_size >= 0 else {
            throw ReaderEBookPackageSnapshotError.unsupportedSource
        }
#if canImport(Darwin)
        let modified = value.st_mtimespec
        let changed = value.st_ctimespec
#else
        let modified = value.st_mtim
        let changed = value.st_ctim
#endif
        return .init(device: UInt64(truncatingIfNeeded: value.st_dev), inode: UInt64(truncatingIfNeeded: value.st_ino), size: Int64(value.st_size),
            modifiedSeconds: Int64(modified.tv_sec), modifiedNanoseconds: Int64(modified.tv_nsec),
            changedSeconds: Int64(changed.tv_sec), changedNanoseconds: Int64(changed.tv_nsec))
    }

    private static func openRegularFile(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw ReaderEBookPackageSnapshotError.invalidSource }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            // NONBLOCK prevents a malicious special file from hanging before
            // fstat rejects it. NOFOLLOW prevents a final-component symlink race.
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw posixError() }
        let result = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do { _ = try fileObservation(fd); return result }
        catch { try? result.close(); throw error }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

#if canImport(Darwin)
/// NSFileCoordinator supports cancellation from the requesting task. The
/// accessor/result variables themselves remain confined to the worker thread.
private final class SnapshotCoordination: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)

    func cancel() { coordinator.cancel() }

    func capture(at sourceURL: URL, maximumBytes: Int64) throws -> ReaderEBookPackageSnapshot {
        try Task.checkCancellation()
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let attributes = try sourceURL.resourceValues(forKeys: [
            .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey
        ])
        guard attributes.isSymbolicLink != true,
              attributes.isRegularFile == true || attributes.isDirectory == true else {
            throw ReaderEBookPackageSnapshotError.unsupportedSource
        }
        var coordinationError: NSError?
        var result: Result<ReaderEBookPackageSnapshot, Error>?
        coordinator.coordinate(readingItemAt: sourceURL, options: .forUploading,
            error: &coordinationError) { coordinatedURL in
            result = Result {
                try Task.checkCancellation()
                return try ReaderEBookPackageSnapshot.retainCoordinatedFile(
                    at: coordinatedURL, maximumBytes: maximumBytes
                )
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ReaderEBookPackageSnapshotError.coordinationDidNotRead }
        try Task.checkCancellation()
        let retained = try result.get()
        if attributes.isDirectory == true {
            return try ReaderEBookDirectorySnapshotArchive.retainContents(
                of: retained, rootName: sourceURL.lastPathComponent, maximumBytes: maximumBytes
            )
        }
        return retained
    }
}
#endif
