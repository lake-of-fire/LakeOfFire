import Foundation

/// One initialization receipt owns the entire register/acknowledge/prepare/
/// restore/load sequence. The token is native input, not a URL or JS payload.
/// A same-URL document replacement must not be recaptured after suspension.
///
/// This function coordinates the real handler callbacks. Callback operations
/// still validate the supplied binding at their own final side-effect boundary
/// (notably WebViewScriptCaller.evaluateJavaScript(requiring:)). A later error
/// cannot roll back an acknowledgment or neutral Article already committed.
@MainActor
enum ReaderEBookInitialization {
    @MainActor
    final class Attempts {
        private var latest: UUID?

        func begin() -> UUID {
            let id = UUID()
            latest = id
            return id
        }

        func isCurrent(_ id: UUID) -> Bool { latest == id }

        func finish(_ id: UUID) {
            if latest == id { invalidate() }
        }

        func invalidate() { latest = nil }
    }

    /// Return one WebKit-bridgeable value after the renderer's own async
    /// completion. Its promise may resolve without opening on supersession.
    static let loadViewerScript = """
        await window.loadEBook({
            url,
            packageSessionID,
            layoutMode,
            pageTurnStyle,
            initialRestore,
            readerPresentationState
        });
        return window.manabiLoadEBookReady === true
            && window.manabiLoadEBookURL === url
            && window.manabiLoadEBookPackageSessionID === packageSessionID;
        """

    static func perform<Binding: Equatable & Sendable, Prepared: Sendable, Restore: Sendable>(
        receiptBinding: Binding?,
        currentBinding: () -> Binding?,
        isCurrentAttempt: () -> Bool = { true },
        registerFrame: (Binding) throws -> Void,
        acknowledge: (Binding) async throws -> Void,
        prepare: (Binding) async throws -> Prepared,
        restore: (Binding) async throws -> Restore,
        publish: (Binding, Prepared, Restore) async throws -> Void,
        didFinish: (Prepared, Result<Void, any Error>) -> Void = { _, _ in }
    ) async throws {
        guard let binding = receiptBinding else { throw CancellationError() }
        func validate() throws {
            try Task.checkCancellation()
            guard currentBinding() == binding, isCurrentAttempt() else { throw CancellationError() }
        }
        try validate()
        try registerFrame(binding)
        try validate()
        try await acknowledge(binding)
        try validate()
        let prepared = try await prepare(binding)
        try validate()
        do {
            let position = try await restore(binding)
            try validate()
            try await publish(binding, prepared, position)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try validate()
            didFinish(prepared, .failure(error))
            throw error
        }
        try validate()
        didFinish(prepared, .success(()))
    }
}

enum ReaderEBookInitializationError: Error {
    case viewerDidNotOpen
}
