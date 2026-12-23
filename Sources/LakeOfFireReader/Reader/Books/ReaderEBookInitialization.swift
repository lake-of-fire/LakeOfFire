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
            readerPresentationState,
            nativeBootstrap
        });
        return window.manabiLoadEBookReady === true
            && window.manabiLoadEBookURL === url
            && window.manabiLoadEBookPackageSessionID === packageSessionID;
        """

#if DEBUG
    static let loadViewerScriptWithColdTrace = """
        globalThis.__manabiColdTrace = true;
        await window.loadEBook({
            url,
            packageSessionID,
            layoutMode,
            pageTurnStyle,
            initialRestore,
            readerPresentationState,
            nativeBootstrap
        });
        const ready = window.manabiLoadEBookReady === true
            && window.manabiLoadEBookURL === url
            && window.manabiLoadEBookPackageSessionID === packageSessionID;
        const p = globalThis.__manabiLoadEBookPerf || {};
        const totalMs = typeof p.tStart === 'number' ? Math.round(performance.now() - p.tStart) : -1;
        return {
            ready,
            perf: `loader=${p.loaderMs ?? -1}ms bookInit=${p.bookInitMs ?? -1}ms viewOpen=${p.viewOpenMs ?? -1}ms display=${p.displayMs ?? -1}ms total=${totalMs}ms`
        };
        """
#endif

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
#if DEBUG
        let coldTrace = ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
        let t0 = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
        try registerFrame(binding)
        try validate()
        try await acknowledge(binding)
#if DEBUG
        let tAck = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
        try validate()
        let prepared = try await prepare(binding)
#if DEBUG
        let tPrepare = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
        try validate()
        do {
            let position = try await restore(binding)
#if DEBUG
            let tRestore = coldTrace ? CFAbsoluteTimeGetCurrent() : 0
#endif
            try validate()
            try await publish(binding, prepared, position)
#if DEBUG
            if coldTrace {
                let tEnd = CFAbsoluteTimeGetCurrent()
                let ms = { (d: Double) in Int((d * 1000).rounded()) }
                print("[COLD-PERF] ebookInit.done ack=\(ms(tAck - t0))ms prepare=\(ms(tPrepare - tAck))ms restore=\(ms(tRestore - tPrepare))ms publish=\(ms(tEnd - tRestore))ms total=\(ms(tEnd - t0))ms")
            }
#endif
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
