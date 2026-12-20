import Foundation
import XCTest
import WebKit
@testable import LakeOfFireReader

@MainActor
private final class InitializationPause {
    private var continuation: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var reached = false

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            reached = true
            observer?.resume()
            observer = nil
        }
    }

    func waitUntilReached() async {
        if reached { return }
        await withCheckedContinuation { observer = $0 }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class ReaderEBookInitializationTests: XCTestCase {
    private struct Binding: Equatable, Sendable {
        let window: Int
        let document: Int
        static let original = Self(window: 1, document: 1)
        static let replacement = Self(window: 1, document: 2)
        static let otherWindow = Self(window: 2, document: 1)
    }

    private enum Stage: Int, CaseIterable {
        case register, acknowledge, prepare, restore, publish
    }

    private enum InjectedError: Error { case failed }

    @MainActor
    private final class Probe {
        var current: Binding? = .original
        var effects = [Stage]()
        var observed = [Binding]()
        var inject: ((Stage) throws -> Void)?
        var pause: (Stage, InitializationPause)?
        var prepared: String? = "native-session"
        var fraction: Double? = 0
        var publication: (String?, Double?)?
        var completions = [Result<Void, any Error>]()
        var isCurrentAttempt: () -> Bool = { true }
        var failureAfterPause: Stage?

        private func record(_ stage: Stage, _ binding: Binding) throws {
            effects.append(stage)
            observed.append(binding)
            try inject?(stage)
        }

        private func recordAsync(_ stage: Stage, _ binding: Binding) async throws {
            try record(stage, binding)
            if let (pausedStage, gate) = pause, stage == pausedStage {
                await gate.wait()
                if failureAfterPause == stage { throw InjectedError.failed }
            }
        }

        func run(receipt: Binding? = .original) async throws {
            try await ReaderEBookInitialization.perform(
                receiptBinding: receipt,
                currentBinding: { self.current },
                isCurrentAttempt: isCurrentAttempt,
                registerFrame: { try self.record(.register, $0) },
                acknowledge: { try await self.recordAsync(.acknowledge, $0) },
                prepare: {
                    try await self.recordAsync(.prepare, $0)
                    return self.prepared
                },
                restore: {
                    try await self.recordAsync(.restore, $0)
                    return self.fraction
                },
                publish: {
                    try await self.recordAsync(.publish, $0)
                    self.publication = ($1, $2)
                },
                didFinish: { _, result in self.completions.append(result) }
            )
        }
    }

    private func rejects(_ probe: Probe, receipt: Binding? = .original,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await probe.run(receipt: receipt)
            XCTFail("Stale initialization completed", file: file, line: line)
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected rejection: \(error)", file: file, line: line)
        }
        XCTAssertNil(probe.publication, file: file, line: line)
    }

    func testExactReceiptReachesEveryStageAndKeepsSavedZero() async throws {
        let probe = Probe()
        try await probe.run()
        XCTAssertEqual(probe.effects, Stage.allCases)
        XCTAssertEqual(probe.observed, Array(repeating: .original, count: 5))
        XCTAssertEqual(probe.publication?.0, "native-session")
        XCTAssertEqual(probe.publication?.1, 0)
        XCTAssertEqual(probe.completions.count, 1)
        try probe.completions.first?.get()
    }

    func testMissingReceiptCannotBorrowCurrentDocument() async {
        let probe = Probe()
        await rejects(probe, receipt: nil)
        XCTAssertTrue(probe.effects.isEmpty)
    }

    func testUnboundCallerCannotRegisterAFrame() async {
        let probe = Probe()
        probe.current = nil
        await rejects(probe)
        XCTAssertTrue(probe.effects.isEmpty)
    }

    func testSameURLReplacementBeforeDeliveryCannotRegisterOrAcknowledge() async {
        let probe = Probe()
        probe.current = .replacement
        await rejects(probe)
        XCTAssertTrue(probe.effects.isEmpty)
    }

    func testAnotherWindowAtSameURLCannotUseTheReceipt() async {
        let probe = Probe()
        probe.current = .otherWindow
        await rejects(probe)
        XCTAssertTrue(probe.effects.isEmpty)
    }

    func testRegistrationReentryStopsBeforeAcknowledgment() async {
        let probe = Probe()
        probe.inject = { if $0 == .register { probe.current = .replacement } }
        await rejects(probe)
        XCTAssertEqual(probe.effects, [.register])
    }

    func testAcknowledgmentReentryCannotRecaptureReplacementForPreparation() async {
        let probe = Probe()
        probe.inject = { if $0 == .acknowledge { probe.current = .replacement } }
        await rejects(probe)
        XCTAssertEqual(probe.effects, [.register, .acknowledge])
    }

    func testUnbindingDuringAcknowledgmentCannotStartPreparation() async {
        let probe = Probe()
        probe.inject = { if $0 == .acknowledge { probe.current = nil } }
        await rejects(probe)
        XCTAssertEqual(probe.effects, [.register, .acknowledge])
    }

    func testPreparationReentryCannotReadReplacementPosition() async {
        let probe = Probe()
        probe.inject = { if $0 == .prepare { probe.current = .replacement } }
        await rejects(probe)
        XCTAssertEqual(probe.effects, [.register, .acknowledge, .prepare])
    }

    func testRestoreReentryCannotPublishToReplacement() async {
        let probe = Probe()
        probe.inject = { if $0 == .restore { probe.current = .replacement } }
        await rejects(probe)
        XCTAssertEqual(probe.effects, [.register, .acknowledge, .prepare, .restore])
    }

    func testEveryStageErrorStopsWithoutFallback() async {
        for failure in Stage.allCases {
            let probe = Probe()
            probe.inject = { if $0 == failure { throw InjectedError.failed } }
            do {
                try await probe.run()
                XCTFail("Stage error was swallowed")
            } catch InjectedError.failed {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(probe.effects, Array(Stage.allCases.prefix(failure.rawValue + 1)))
            XCTAssertNil(probe.publication)
            if failure == .restore || failure == .publish {
                XCTAssertEqual(probe.completions.count, 1)
                guard case let .failure(error)? = probe.completions.first, error is InjectedError else {
                    XCTFail("Expected the prepared opening to receive its original failure")
                    continue
                }
            } else {
                XCTAssertTrue(probe.completions.isEmpty)
            }
        }
    }

    func testOnlyInvitedDocumentCanStartAndDuplicateReceiptsCannotRestartIt() throws {
        let attempts = ReaderEBookInitialization.Attempts<Binding>()
        let original = try XCTUnwrap(attempts.invite(binding: .original))
        XCTAssertEqual(attempts.invite(binding: .original), original)
        XCTAssertNil(attempts.accept(binding: .otherWindow, hostID: original))
        let replacement = try XCTUnwrap(attempts.invite(binding: .replacement))
        XCTAssertNotEqual(original, replacement)
        XCTAssertNil(attempts.accept(binding: .original, hostID: original))
        XCTAssertNil(attempts.accept(binding: .replacement, hostID: original))
        let attempt = try XCTUnwrap(attempts.accept(binding: .replacement, hostID: replacement))
        XCTAssertNil(attempts.accept(binding: .replacement, hostID: replacement))
        XCTAssertNil(attempts.invite(binding: .replacement))
        attempts.finish(attempt, succeeded: true)
        XCTAssertNil(attempts.accept(binding: .replacement, hostID: replacement))
        attempts.invalidate()
        XCTAssertNil(attempts.accept(binding: .replacement, hostID: replacement))
        XCTAssertNotEqual(attempts.invite(binding: .replacement), replacement)
    }

    func testRetriesRespectActiveCompletedFailedAndInvalidatedBindings() throws {
        let attempts = ReaderEBookInitialization.Attempts<Binding>()
        let first = try XCTUnwrap(attempts.begin(binding: .original, isRetry: false))
        XCTAssertNil(attempts.begin(binding: .original, isRetry: true))
        attempts.finish(first, succeeded: false)
        let retry = try XCTUnwrap(attempts.begin(binding: .original, isRetry: true))
        attempts.finish(retry, succeeded: true)
        XCTAssertNil(attempts.begin(binding: .original, isRetry: true))
        let replacement = try XCTUnwrap(attempts.begin(binding: .replacement, isRetry: true))
        attempts.invalidate()
        XCTAssertFalse(attempts.isCurrent(replacement))
        XCTAssertNotNil(attempts.begin(binding: .replacement, isRetry: true))
    }

    func testSameBindingReopenRetiresSuspendedRendererSuccessAndFailure() async throws {
        for fails in [false, true] {
            let attempts = ReaderEBookInitialization.Attempts<Binding>()
            let first = try XCTUnwrap(attempts.begin(binding: .original, isRetry: false))
            let probe = Probe(), gate = InitializationPause()
            probe.isCurrentAttempt = { attempts.isCurrent(first) }
            probe.pause = (.publish, gate)
            if fails { probe.failureAfterPause = .publish }
            let task = Task { @MainActor in
                defer { attempts.finish(first, succeeded: false) }
                do {
                    try await probe.run()
                    XCTFail("Superseded renderer reported success")
                } catch is CancellationError {
                } catch {
                    XCTFail("Superseded renderer reported failure: \(error)")
                }
            }
            await gate.waitUntilReached()
            XCTAssertTrue(probe.completions.isEmpty)
            let replacement = attempts.begin(binding: .original, isRetry: false)
            gate.resume()
            await task.value
            XCTAssertTrue(probe.completions.isEmpty)
            XCTAssertTrue(attempts.isCurrent(try XCTUnwrap(replacement)))
            XCTAssertNil(attempts.begin(binding: .original, isRetry: true))
        }
    }

    func testNoPreparerStillRequiresExactBindingAndAllowsNoSavedState() async throws {
        let probe = Probe()
        probe.prepared = nil
        probe.fraction = nil
        try await probe.run()
        XCTAssertEqual(probe.effects, Stage.allCases)
        XCTAssertNotNil(probe.publication)
        XCTAssertNil(probe.publication?.0)
        XCTAssertNil(probe.publication?.1)
    }

    func testAlreadyCanceledCallerHasNoSideEffects() async {
        let probe = Probe()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await rejects(probe)
        }
        await task.value
        XCTAssertTrue(probe.effects.isEmpty)
    }

    func testCancellationDuringAcknowledgmentStopsPreparation() async {
        let probe = Probe()
        probe.inject = { stage in
            if stage == .acknowledge { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let task = Task { @MainActor in await rejects(probe) }
        await task.value
        XCTAssertEqual(probe.effects, [.register, .acknowledge])
    }

    func testSuspendedAcknowledgmentCannotAdoptSameURLReplacement() async {
        let probe = Probe(), gate = InitializationPause()
        probe.pause = (.acknowledge, gate)
        let task = Task { @MainActor in await rejects(probe) }
        await gate.waitUntilReached()
        XCTAssertEqual(probe.effects, [.register, .acknowledge])
        probe.current = .replacement
        gate.resume()
        await task.value
        XCTAssertEqual(probe.effects, [.register, .acknowledge])
    }

    func testUncooperativePreparationCannotReturnAfterCallerCancellation() async {
        let probe = Probe(), gate = InitializationPause()
        probe.pause = (.prepare, gate)
        let task = Task { @MainActor in await rejects(probe) }
        await gate.waitUntilReached()
        task.cancel()
        gate.resume()
        await task.value
        XCTAssertEqual(probe.effects, [.register, .acknowledge, .prepare])
    }

    func testRestoreSuspensionCannotPublishIntoAnotherWindow() async {
        let probe = Probe(), gate = InitializationPause()
        probe.pause = (.restore, gate)
        let task = Task { @MainActor in await rejects(probe) }
        await gate.waitUntilReached()
        probe.current = .otherWindow
        gate.resume()
        await task.value
        XCTAssertEqual(probe.effects, [.register, .acknowledge, .prepare, .restore])
    }

    func testFreshReplacementReceiptSucceedsAfterStaleOneIsRejected() async throws {
        let stale = Probe(), gate = InitializationPause()
        stale.pause = (.acknowledge, gate)
        let task = Task { @MainActor in await rejects(stale) }
        await gate.waitUntilReached()
        stale.current = .replacement
        let fresh = Probe()
        fresh.current = .replacement
        fresh.fraction = 0.75
        try await fresh.run(receipt: .replacement)
        gate.resume()
        await task.value
        XCTAssertEqual(fresh.effects, Stage.allCases)
        XCTAssertEqual(fresh.observed, Array(repeating: .replacement, count: 5))
        XCTAssertEqual(fresh.publication?.1, 0.75)
        XCTAssertNil(stale.publication)
    }
}

// Both the package and the app-hosted target provide a platform-specific
// mount fixture. Keep the renderer contract identical in both test hosts.
extension EBookRenderReadyNativeIntegrationTests {
    @MainActor
    func testInitializationAwaitsTheRequestedRendererAndRejectsSupersededLoads() async throws {
        let loaded = expectation(description: "EPUB viewer loaded")
        let fixture = Fixture(loaded: loaded, pending: loaded, ready: loaded)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(fixture, forURLScheme: "ebook")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = fixture
        let closeHost = try Self.mountWebView(webView)
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            closeHost()
        }
        let url = try XCTUnwrap(URL(string: "ebook://ebook/load/fixture.epub"))
        webView.load(URLRequest(url: url))
        await fulfillment(of: [loaded], timeout: 10)

        // Exercise the production host script with an asynchronous renderer.
        // Even a same-package reopen can supersede the original load.
        _ = try await webView.evaluateJavaScript("""
            window.loadEBook = async ({url, packageSessionID, initialRestore}) => {
                window.manabiLoadEBookReady = false;
                window.manabiLoadEBookToken = 1;
                await new Promise(resolve => setTimeout(resolve, 0));
                const mode = initialRestore.mode;
                if (mode === 'replaced') window.manabiLoadEBookToken++;
                window.manabiLoadEBookURL = mode === 'otherBook' ? url + '.other' : url;
                window.manabiLoadEBookPackageSessionID = mode === 'otherLease' ? null : packageSessionID;
                window.manabiLoadEBookReady = mode !== 'unready';
                return {superseded: mode === 'superseded'};
            };
            true;
            """)
        for mode in ["ready", "replaced", "otherBook", "otherLease", "unready", "superseded"] {
            let ready = try await webView.callAsyncJavaScript(
                ReaderEBookInitialization.loadViewerScript,
                arguments: [
                    "url": url.absoluteString,
                    "packageSessionID": UUID().uuidString.lowercased(),
                    "layoutMode": "paginated",
                    "initialRestore": ["mode": mode],
                    "readerPresentationState": [String: String](),
                ],
                in: nil,
                contentWorld: .page
            )
            XCTAssertEqual(ready as? Bool, mode == "ready", mode)
        }
    }
}
