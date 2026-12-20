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
    /// A retry can arrive before the acknowledgement crosses back to WebKit.
    /// Only a fresh initialization or a different document may replace an active
    /// attempt. Late cleanup must never retire its replacement.
    @MainActor
    final class Attempts<Binding: Equatable> {
        private var latest: UUID?
        private var activeOrCompletedBinding: Binding?
        private var invitation: (binding: Binding, id: String)?

        // Repeated SwiftUI updates may announce the same document. A replacement
        // binding (even at the same URL) must never accept the old receipt.
        func invite(binding: Binding) -> String? {
            guard activeOrCompletedBinding != binding else { return nil }
            if let invitation, invitation.binding == binding { return invitation.id }
            let id = UUID().uuidString
            invitation = (binding, id)
            return id
        }

        func accept(binding: Binding, hostID: String) -> UUID? {
            guard let invitation, invitation.binding == binding, invitation.id == hostID else { return nil }
            return begin(binding: binding, isRetry: true)
        }

        func begin(binding: Binding, isRetry: Bool) -> UUID? {
            if isRetry, activeOrCompletedBinding == binding { return nil }
            let id = UUID()
            latest = id
            activeOrCompletedBinding = binding
            return id
        }

        func isCurrent(_ id: UUID) -> Bool { latest == id }

        func finish(_ id: UUID, succeeded: Bool) {
            guard isCurrent(id) else { return }
            latest = nil
            if !succeeded { activeOrCompletedBinding = nil }
        }

        func invalidate() {
            invitation = nil
            latest = nil
            activeOrCompletedBinding = nil
        }
    }

    // A superseded open can resolve normally. Check the exact renderer load,
    // even when its replacement opens the same URL and package capability.
    static let loadViewerScript = """
        const opening = window.loadEBook({
            url,
            packageSessionID,
            layoutMode,
            initialRestore,
            readerPresentationState
        });
        const token = window.manabiLoadEBookToken;
        const result = await opening;
        return token != null && window.manabiLoadEBookToken === token
            && result?.superseded !== true
            && window.manabiLoadEBookReady === true
            && window.manabiLoadEBookURL === url
            && window.manabiLoadEBookPackageSessionID === packageSessionID;
        """

    enum LoadError: Error {
        case viewerDidNotOpen
    }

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
