import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore

enum ReaderLoadingOverlayTimingPolicy {
    static func hideDelayNanoseconds(
        elapsedNanoseconds: UInt64,
        minimumVisibleNanoseconds: UInt64,
        hideDebounceNanoseconds: UInt64,
        hidesImmediately: Bool
    ) -> UInt64 {
        let remainingNanoseconds = minimumVisibleNanoseconds > elapsedNanoseconds
            ? minimumVisibleNanoseconds - elapsedNanoseconds
            : 0
        return hidesImmediately ? remainingNanoseconds : max(remainingNanoseconds, hideDebounceNanoseconds)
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
    // Keep the spinner visible through a brief handoff between load owners.
    private let hideDebounceNanoseconds: UInt64 = 45_000_000

    @MainActor
    private final class OverlayScheduler: ObservableObject {
        var showWorkItem: DispatchWorkItem?
        var hideWorkItem: DispatchWorkItem?
        var showVisibilityTask: Task<Void, Never>?
        var hideVisibilityTask: Task<Void, Never>?
        var visibleSince: Date?
        var latestHidesImmediately = false
        var statusDisplayGeneration = 0

        init(visibleSince: Date?, latestHidesImmediately: Bool = false) {
            self.visibleSince = visibleSince
            self.latestHidesImmediately = latestHidesImmediately
        }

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
    }

    @State private var displayedMessage: String?
    @State private var isShowingStatus = false
    @State private var isVisible = false
    @State private var latestIsLoading = false
    @State private var latestStatusMessage: String?
    @StateObject private var scheduler: OverlayScheduler

    init(
        isLoading: Bool,
        statusMessage: String?,
        showDelayNanoseconds: UInt64,
        showsImmediately: Bool,
        hidesImmediately: Bool
    ) {
        self.isLoading = isLoading
        self.statusMessage = statusMessage
        self.showDelayNanoseconds = showDelayNanoseconds
        self.showsImmediately = showsImmediately
        self.hidesImmediately = hidesImmediately
        let initiallyVisible = isLoading && showsImmediately
        _isVisible = State(initialValue: initiallyVisible)
        _latestIsLoading = State(initialValue: isLoading)
        _latestStatusMessage = State(initialValue: statusMessage)
        _scheduler = StateObject(wrappedValue: OverlayScheduler(visibleSince: initiallyVisible ? Date() : nil, latestHidesImmediately: hidesImmediately))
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
            syncVisibility()
            syncStatusDisplay()
        }
        .onChange(of: hidesImmediately) { immediate in
            scheduler.latestHidesImmediately = immediate
            guard immediate, !latestIsLoading, isVisible else { return }
            syncVisibility(hidesImmediately: true)
        }
        .onChange(of: showsImmediately) { immediate in
            // Navigation can take over an already pending background load.
            guard immediate, isLoading else { return }
            latestIsLoading = true
            syncVisibility()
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
            syncVisibility()
            syncStatusDisplay()
        }
        .onDisappear {
            scheduler.statusDisplayGeneration &+= 1
            scheduler.cancelShowWork()
            scheduler.cancelHideWork()
            scheduler.cancelVisibilityWork()
            displayedMessage = nil
            isShowingStatus = false
            isVisible = false
            scheduler.visibleSince = nil
        }
    }

    private var overlayColor: Color {
        readerThemeBackgroundColor(
            colorScheme: colorScheme, lightModeTheme: lightModeTheme, darkModeTheme: darkModeTheme
        )
    }

    @MainActor
    private func syncVisibility(hidesImmediately overrideHidesImmediately: Bool? = nil) {
        scheduler.cancelVisibilityWork()

        if latestIsLoading {
            guard !isVisible else { return }
            if showDelayNanoseconds == 0 {
                isVisible = true
                scheduler.visibleSince = Date()
                return
            }

            scheduler.showVisibilityTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: showDelayNanoseconds)
                guard !Task.isCancelled else { return }
                scheduler.showVisibilityTask = nil
                guard latestIsLoading, !isVisible else { return }
                isVisible = true
                scheduler.visibleSince = Date()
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
            return
        }

        scheduler.hideVisibilityTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: hideDelayNanoseconds)
            guard !Task.isCancelled else { return }
            scheduler.hideVisibilityTask = nil
            guard !latestIsLoading else { return }
            isVisible = false
            scheduler.visibleSince = nil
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
                guard generation == scheduler.statusDisplayGeneration else { return }
                scheduler.showWorkItem = nil
                guard latestIsLoading,
                      isVisible,
                      displayedMessage == message else { return }
                isShowingStatus = true
            }
            scheduler.showWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: workItem)
        } else {
            if displayedMessage != nil {
                scheduleHide(generation: generation)
                return
            }
        }
    }

    @MainActor
    private func scheduleHide(generation: Int) {
        scheduler.cancelHideWork()

        guard isShowingStatus || displayedMessage != nil else { return }

        let workItem = DispatchWorkItem {
            guard generation == scheduler.statusDisplayGeneration else { return }
            scheduler.hideWorkItem = nil
            isShowingStatus = false
            displayedMessage = nil
        }
        scheduler.hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: workItem)
    }
}
