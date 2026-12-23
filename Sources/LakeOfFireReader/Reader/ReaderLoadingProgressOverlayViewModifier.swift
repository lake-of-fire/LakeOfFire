import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore

internal enum ReaderLoadingOverlayTimingPolicy {
    static func hideDelayNanoseconds(
        elapsedNanoseconds: UInt64,
        minimumVisibleNanoseconds: UInt64,
        hideDebounceNanoseconds: UInt64,
        hidesImmediately: Bool
    ) -> UInt64 {
        let remainingNanoseconds = minimumVisibleNanoseconds > elapsedNanoseconds
            ? (minimumVisibleNanoseconds - elapsedNanoseconds)
            : 0
        return hidesImmediately
            ? remainingNanoseconds
            : max(remainingNanoseconds, hideDebounceNanoseconds)
    }
}

public struct ReaderLoadingProgressOverlayViewModifier: ViewModifier {
    let isLoading: Bool
    let statusMessage: String?
    let showsImmediately: Bool
    let hidesImmediately: Bool
    let failureMessage: String?
    let retry: (() -> Void)?

    public init(
        isLoading: Bool,
        statusMessage: String? = nil,
        showsImmediately: Bool = false,
        hidesImmediately: Bool = false,
        failureMessage: String? = nil,
        retry: (() -> Void)? = nil
    ) {
        self.isLoading = isLoading
        self.statusMessage = statusMessage
        self.showsImmediately = showsImmediately
        self.hidesImmediately = hidesImmediately
        self.failureMessage = failureMessage
        self.retry = retry
    }

    public func body(content: Content) -> some View {
        content
            .overlay {
                ReaderLoadingOverlay(
                    isLoading: isLoading && failureMessage == nil,
                    statusMessage: statusMessage,
                    showDelayNanoseconds: showsImmediately ? 0 : 200_000_000,
                    showsImmediately: showsImmediately,
                    hidesImmediately: hidesImmediately
                )
            }
            .overlay {
                if let failureMessage {
                    VStack(spacing: 16) {
                        Text(failureMessage)
                            .multilineTextAlignment(.center)
                        Button("Retry") { retry?() }
                            .accessibilityIdentifier("ReaderPreparationRetry")
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ReaderPreparationFailure")
                }
            }
    }
}

private struct ReaderLoadingOverlay: View {
    let isLoading: Bool
    let statusMessage: String?
    let showDelayNanoseconds: UInt64
    let showsImmediately: Bool
    let hidesImmediately: Bool

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("lightModeTheme") private var lightModeTheme: LightModeTheme = .white
    @AppStorage("darkModeTheme") private var darkModeTheme: DarkModeTheme = .black

    private let minimumVisibleNanoseconds: UInt64 = 250_000_000
    /// Bridges brief true -> false -> true handoff dips (e.g., restore handoff
    /// into WebKit commit into ebook-viewer load) so an active spinner never
    /// blinks off and back on during a continuous load.
    private let hideDebounceNanoseconds: UInt64 = 45_000_000

#if DEBUG
    private static let traceEnabled = ProcessInfo.processInfo.environment["MANABI_LOADING_TRACE"] == "1"
        || ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1"
    private static func trace(_ event: String, isLoading: Bool, isVisible: Bool, showsImmediately: Bool, detail: String = "") {
        guard traceEnabled else { return }
        let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        NSLog("%@", "[LOADING-TRACE] t=\(uptime) overlay.\(event) isLoading=\(isLoading) isVisible=\(isVisible) immediate=\(showsImmediately)\(detail.isEmpty ? "" : " \(detail)")")
    }
#endif

    @MainActor
    private final class OverlayScheduler: ObservableObject {
        var showWorkItem: DispatchWorkItem?
        var hideWorkItem: DispatchWorkItem?
        var showVisibilityTask: Task<Void, Never>?
        var hideVisibilityTask: Task<Void, Never>?
        var visibleSince: Date?
        var latestHidesImmediately = false
        var statusDisplayGeneration = 0

        deinit {
            showWorkItem?.cancel()
            hideWorkItem?.cancel()
            showVisibilityTask?.cancel()
            hideVisibilityTask?.cancel()
        }

        func cancelVisibilityWork() {
            showVisibilityTask?.cancel()
            showVisibilityTask = nil
            hideVisibilityTask?.cancel()
            hideVisibilityTask = nil
        }

        func cancelShowWork() {
            showWorkItem?.cancel()
            showWorkItem = nil
        }

        func cancelHideWork() {
            hideWorkItem?.cancel()
            hideWorkItem = nil
        }

        func cancelAllWork() {
            cancelShowWork()
            cancelHideWork()
        }
    }

    @State private var displayedMessage: String?
    @State private var isShowingStatus = false
    @State private var isVisible = false
    @State private var latestIsLoading = false
    @State private var latestStatusMessage: String?
    @StateObject private var scheduler = OverlayScheduler()

    init(
        isLoading: Bool,
        statusMessage: String?,
        showDelayNanoseconds: UInt64,
        showsImmediately: Bool,
        hidesImmediately: Bool = false
    ) {
        self.isLoading = isLoading
        self.statusMessage = statusMessage
        self.showDelayNanoseconds = showDelayNanoseconds
        self.showsImmediately = showsImmediately
        self.hidesImmediately = hidesImmediately
        let initiallyVisible = isLoading && showsImmediately
        _isVisible = State(initialValue: initiallyVisible)
        let initialScheduler = OverlayScheduler()
        initialScheduler.visibleSince = initiallyVisible ? Date() : nil
        initialScheduler.latestHidesImmediately = hidesImmediately
        _scheduler = StateObject(wrappedValue: initialScheduler)
        _latestIsLoading = State(initialValue: isLoading)
        _latestStatusMessage = State(initialValue: statusMessage)
    }

    var body: some View {
        let _ = { scheduler.latestHidesImmediately = hidesImmediately }()
        ZStack {
            Rectangle()
                .fill(overlayColor)
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.secondary)
                Group {
                    if let message = displayedMessage, !message.isEmpty {
                        Text(message)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .opacity(isShowingStatus ? 1 : 0)
                            .scaleEffect(isShowingStatus ? 1 : 0.98)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 24)
                .animation(.easeInOut(duration: 0.2), value: isShowingStatus)
            }
        }
        .ignoresSafeArea(.all)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .accessibilityIdentifier(
            isVisible
                ? "ReaderLoadingOverlay"
                : "ReaderLoadingOverlay.Hidden"
        )
        .accessibilityHidden(!isVisible)
        .animation(showsImmediately ? nil : .easeInOut(duration: 0.2), value: isVisible)
        .onChange(of: isLoading) { newValue in
            latestIsLoading = newValue
            latestStatusMessage = statusMessage
#if DEBUG
            Self.trace("onChange.isLoading", isLoading: newValue, isVisible: isVisible, showsImmediately: showsImmediately, detail: "hideImm=\(hidesImmediately || scheduler.latestHidesImmediately)")
#endif
            syncVisibility()
            syncStatusDisplay()
        }
        .onChange(of: hidesImmediately) { newValue in
            scheduler.latestHidesImmediately = newValue
            if newValue && !latestIsLoading && isVisible {
#if DEBUG
                Self.trace("onChange.hidesImmediately", isLoading: latestIsLoading, isVisible: isVisible, showsImmediately: showsImmediately, detail: "hideImm=true")
#endif
                syncVisibility(hidesImmediately: true)
            }
        }
        .onChange(of: showsImmediately) { newValue in
            if newValue && latestIsLoading && !isVisible {
#if DEBUG
                Self.trace("onChange.showsImmediately", isLoading: latestIsLoading, isVisible: isVisible, showsImmediately: newValue)
#endif
                syncVisibility()
            }
        }
        .onChange(of: statusMessage) { _ in
            latestStatusMessage = statusMessage
            syncStatusDisplay()
        }
        .onChange(of: isVisible) { _ in
            syncStatusDisplay()
        }
        .onAppear {
            latestIsLoading = isLoading
            latestStatusMessage = statusMessage
#if DEBUG
            Self.trace("onAppear", isLoading: isLoading, isVisible: isVisible, showsImmediately: showsImmediately)
#endif
            syncVisibility()
            syncStatusDisplay()
        }
        .onDisappear {
            scheduler.cancelAllWork()
            displayedMessage = nil
            isShowingStatus = false
            scheduler.cancelVisibilityWork()
            isVisible = false
            scheduler.visibleSince = nil
        }
    }

    private var overlayColor: Color {
        readerThemeBackgroundColor(
            colorScheme: colorScheme,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme
        )
    }

    @MainActor
    private func syncVisibility(hidesImmediately overrideHidesImmediately: Bool? = nil) {
        scheduler.cancelVisibilityWork()

        if latestIsLoading {
            if isVisible {
                return
            }
            if showDelayNanoseconds == 0 {
                isVisible = true
                scheduler.visibleSince = Date()
#if DEBUG
                Self.trace("shown.immediate", isLoading: latestIsLoading, isVisible: true, showsImmediately: showsImmediately)
#endif
                return
            }

            scheduler.showVisibilityTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: showDelayNanoseconds)
                if Task.isCancelled { return }
                guard latestIsLoading else { return }
                if !isVisible {
                    isVisible = true
                    scheduler.visibleSince = Date()
#if DEBUG
                    Self.trace("shown.delayed", isLoading: latestIsLoading, isVisible: true, showsImmediately: showsImmediately)
#endif
                }
            }
            return
        }

        guard isVisible else {
            scheduler.visibleSince = nil
            return
        }

        let shownAt = scheduler.visibleSince ?? Date()
        let elapsedSeconds = Date().timeIntervalSince(shownAt)
        let elapsedNanoseconds = UInt64(max(0, elapsedSeconds) * 1_000_000_000)
        let effectiveHidesImmediately = overrideHidesImmediately ?? (hidesImmediately || scheduler.latestHidesImmediately)
        let hideDelayNanoseconds = ReaderLoadingOverlayTimingPolicy.hideDelayNanoseconds(
            elapsedNanoseconds: elapsedNanoseconds,
            minimumVisibleNanoseconds: minimumVisibleNanoseconds,
            hideDebounceNanoseconds: hideDebounceNanoseconds,
            hidesImmediately: effectiveHidesImmediately
        )

        if hideDelayNanoseconds == 0 {
            isVisible = false
            scheduler.visibleSince = nil
#if DEBUG
            Self.trace("hidden", isLoading: latestIsLoading, isVisible: false, showsImmediately: showsImmediately, detail: "hideDelayMs=0 hideImm=\(effectiveHidesImmediately)")
#endif
            return
        }

        scheduler.hideVisibilityTask = Task { @MainActor in
            if hideDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: hideDelayNanoseconds)
            }
            if Task.isCancelled { return }
            guard !latestIsLoading else { return }
            isVisible = false
            scheduler.visibleSince = nil
#if DEBUG
            Self.trace("hidden", isLoading: latestIsLoading, isVisible: false, showsImmediately: showsImmediately, detail: "hideDelayMs=\(hideDelayNanoseconds / 1_000_000) hideImm=\(effectiveHidesImmediately)")
#endif
        }
    }

    @MainActor
    private func syncStatusDisplay() {
        scheduler.statusDisplayGeneration &+= 1
        let generation = scheduler.statusDisplayGeneration
        scheduler.cancelShowWork()

        if !latestIsLoading {
            scheduler.cancelHideWork()
            displayedMessage = nil
            isShowingStatus = false
            return
        }

        let trimmedMessage = latestStatusMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMessage = !(trimmedMessage?.isEmpty ?? true)

        if !hasMessage, displayedMessage != nil, !isVisible {
            scheduler.cancelHideWork()
            displayedMessage = nil
            isShowingStatus = false
            return
        }

        guard isVisible else {
            return
        }

        if hasMessage, let message = trimmedMessage {
            scheduler.cancelHideWork()
            let sameMessage = displayedMessage == message
            displayedMessage = message

            if sameMessage && (isShowingStatus || scheduler.showWorkItem != nil) {
                return
            }

            let workItem = DispatchWorkItem {
                guard generation == scheduler.statusDisplayGeneration,
                      latestIsLoading,
                      isVisible,
                      displayedMessage == message else { return }
                isShowingStatus = true
            }
            scheduler.showWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: workItem)
        } else {
            if displayedMessage != nil {
                scheduleHide()
                return
            }
        }
    }

    @MainActor
    private func scheduleHide() {
        scheduler.cancelHideWork()

        guard isShowingStatus || displayedMessage != nil else { return }

        let workItem = DispatchWorkItem {
            isShowingStatus = false
            displayedMessage = nil
        }
        scheduler.hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: workItem)
    }

}
