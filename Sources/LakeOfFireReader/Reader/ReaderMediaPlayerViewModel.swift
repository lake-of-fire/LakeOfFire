import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import SwiftSoup
import RealmSwift
import Combine
import CoreFoundation
import RealmSwiftGaps
import WebKit
import AVFoundation
import JapaneseLanguageTools

@inline(__always)
private func mediaDebugPrint(_ values: Any..., separator: String = " ", terminator: String = "\n") {
#if DEBUG
    let output = values.map { String(describing: $0) }.joined(separator: separator)
    Swift.print(output, terminator: terminator)
#endif
}

public enum LakeOfFireTestDefaults {
    public static func isolatedIfEnabled(suiteName: String? = nil) -> UserDefaults {
#if DEBUG
        if ProcessInfo.processInfo.environment["MANABI_TEST_APP_GROUP_PER_PID"] == "1" {
            let base = (suiteName?.isEmpty == false ? suiteName! : "standard")
            let isolatedSuite = "io.manabi.test-defaults.\(getpid()).\(base)"
            if let defaults = UserDefaults(suiteName: isolatedSuite) {
                return defaults
            }
        }
#endif
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}

private struct ReaderReadAloudVoiceConfiguration: Equatable {
    let selectedIdentifier: String
    let language: String
}

/// Published with progress so that a word can never belong to the previous
/// sentence. Offsets match JavaScript strings, even after speaking a suffix.
public struct ReaderSpeechHighlight: Equatable, Sendable {
    public let sentenceIdentifier: String?
    public let utf16Range: NSRange?
}

private struct ReaderTTSProgressPresentation: Equatable {
    var value: Double = 0
    var upperBound: Double = 1
    var highlight = ReaderSpeechHighlight(sentenceIdentifier: nil, utf16Range: nil)
    var sentenceText: String?
}

private func resolveReaderReadAloudVoice(
    selectedIdentifier: String,
    language: String
) -> AVSpeechSynthesisVoice? {
    let languageCode = language.split(separator: "-").first?.lowercased() ?? ""
    if !selectedIdentifier.isEmpty,
       let selectedVoice = AVSpeechSynthesisVoice(identifier: selectedIdentifier),
       selectedVoice.language.split(separator: "-").first?.lowercased() == languageCode {
        return selectedVoice
    }
    if let exactVoice = AVSpeechSynthesisVoice(language: language) {
        return exactVoice
    }
    return AVSpeechSynthesisVoice.speechVoices().first { voice in
        voice.language.split(separator: "-").first?.lowercased() == languageCode
    }
}

@MainActor
public class ReaderMediaPlayerViewModel: NSObject, ObservableObject {
    /// Changes only for transport/presentation commands, never progress ticks.
    public private(set) var playbackInteractionRevision: UInt64 = 0
    @Published public var isMediaPlayerPresented = false {
        didSet { if isMediaPlayerPresented != oldValue { playbackInteractionRevision &+= 1 } }
    }
    @Published public var audioURLs = [URL]()
    @Published public var isPlaying = false
    @Published public private(set) var hasStartedPlaybackForCurrentContent = false
    @Published public private(set) var currentContentLoadID = UUID()
    @Published public var isTemporarilySuspendedForLoading = false
    @Published public private(set) var isRecordedAudioSuspendedForLookup = false
    @Published public private(set) var shouldResumeRecordedAudioAfterLookupDismissal = false
    @Published public private(set) var isAITTSSuspendedForLookup = false
    @Published public private(set) var shouldResumeAITTSAfterLookupDismissal = false
    @Published public var playbackSource: ReaderPlaybackSource = .recordedAudio {
        didSet { if playbackSource != oldValue { playbackInteractionRevision &+= 1 } }
    }
    @Published public var autoplayRequestToken: UUID?
    @Published private var ttsProgressPresentation = ReaderTTSProgressPresentation()
    public var ttsProgressValue: Double { ttsProgressPresentation.value }
    public var ttsProgressUpperBound: Double { ttsProgressPresentation.upperBound }
    public var ttsCurrentHighlight: ReaderSpeechHighlight { ttsProgressPresentation.highlight }
    public var ttsCurrentSentenceIdentifier: String? { ttsCurrentHighlight.sentenceIdentifier }
    public var ttsCurrentSentenceText: String? { ttsProgressPresentation.sentenceText }
    @Published public private(set) var ttsUtteranceCount: Int = 0
    @Published public private(set) var hasPreparedAITTS = false
    @Published public private(set) var ttsQueueGeneration: Int = 0
    @Published public private(set) var ttsPlaybackCompletionGeneration: Int = 0
    /// Queue identity paired with the latest completion event. A later queue
    /// must not inherit an earlier event delivered by a deferred UI observer.
    @Published public private(set) var ttsPlaybackCompletedQueueGeneration: Int?
    @Published public private(set) var readAloudPreparationState: ReaderReadAloudPreparationState = .idle
    @Published public private(set) var playbackFailure: ReaderPlaybackFailure?
    @Published public private(set) var ttsPreparedEbookSectionIndex: Int?

    // Test hook so unit tests can avoid real AVSpeechSynthesizer playback latency.
    var shouldEnqueueSpeechSynthesizerUtterances = true

    private let readAloudController: ReaderReadAloudController
    private let readAloudVoiceResolver: (String, String) -> AVSpeechSynthesisVoice?
    private var automaticRefreshPlayback: (contentKey: String, loadID: UUID, intent: WebViewNavigator.IssuedNavigationIdentity, contentIsCurrent: @Sendable () -> Bool)?
    private var currentContentKey: String?
    private var currentContentURL: URL?
    private var initialRestorePresentation: (contentKey: String, contentLoadID: UUID, interactionRevision: UInt64)?
    private var didPreserveInitialRestoreDocumentCommit = false
    private var ttsUtterances = [ReaderTTSUtterance]()
    private var ttsSentenceIdentifierToIndex = [String: Int]()
    // Native utterances may start partway through a sentence after a rate
    // change or failed resume. Delegate ranges are relative to that suffix.
    private var nativeSpeechPositions = [ObjectIdentifier: (index: Int, utf16Offset: Int)]()
    private var ttsCurrentUtteranceIndex: Int = 0
    private var ttsCurrentCharacterRange: NSRange?
    private let readAloudAudioSessionLeaseFactory: @MainActor () throws -> any ReaderReadAloudAudioSessionLease
    private var readAloudAudioSessionLease: (any ReaderReadAloudAudioSessionLease)?
    private var ttsVoiceLanguage = "ja-JP"
    private var cachedReadAloudVoiceConfiguration: ReaderReadAloudVoiceConfiguration?
    private var cachedReadAloudVoice: AVSpeechSynthesisVoice?
    private var readAloudPreparationID: UUID?
    private var nativeAITTSQueueGeneration = 0
    private var ttsDelegateProgressRevision: UInt64 = 0
    private var nextAITTSUtteranceIndexToEnqueue = 0
    private var needsReadAloudQueueRebuild = false
    private let aittsQueueWindowSize = 8
    private var shouldResumeAITTSAfterAudioInterruption = false
    private var isReadAloudAudioInterruptionActive = false
    private var didPublishCompletionForCurrentQueue = false
    private static let readAloudPositionsKey = "readerReadAloudPlaybackPositions"

    public static var readAloudDefaults: UserDefaults {
        LakeOfFireTestDefaults.isolatedIfEnabled()
    }

    public override convenience init() {
        self.init(readAloudController: ReaderReadAloudController())
    }

    init(
        readAloudController: ReaderReadAloudController,
        readAloudAudioSessionLeaseFactory: @escaping @MainActor () throws -> any ReaderReadAloudAudioSessionLease = {
            try ManabiSpokenAudioSession.acquire(.readAloud)
        },
        readAloudVoiceResolver: @escaping (String, String) -> AVSpeechSynthesisVoice? =
            resolveReaderReadAloudVoice
    ) {
        self.readAloudController = readAloudController
        self.readAloudAudioSessionLeaseFactory = readAloudAudioSessionLeaseFactory
        self.readAloudVoiceResolver = readAloudVoiceResolver
        super.init()
        readAloudController.delegate = self
        if #available(iOS 17.0, macOS 14.0, watchOS 10.0, *) {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleAvailableVoicesDidChange),
                name: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
                object: nil
            )
        }
#if os(iOS)
        // Observe by name so setup does not initialize the shared audio session.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
#endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public var hasAnyPlayableMedia: Bool {
        hasRecordedAudio || hasPreparedAITTS
    }

    public var shouldShowMinimizedPlaybackControls: Bool {
        isMediaPlayerPresented && hasStartedPlaybackForCurrentContent
    }

    public var hasRecordedAudio: Bool {
        audioURLs.contains(where: ReaderRecordedAudioFormat.isPlaybackCandidate)
    }

    public var isPreparingReadAloud: Bool {
        readAloudPreparationState == .preparing
    }

    public var readAloudErrorMessage: String? {
        guard case let .failed(message) = readAloudPreparationState else { return nil }
        return message
    }

    public var playbackErrorMessage: String? {
        playbackFailure?.message
    }

    public var alertFailure: ReaderPlaybackFailure? {
        get {
            readAloudErrorMessage.map(ReaderPlaybackFailure.readAloudPreparation)
                ?? playbackFailure
        }
        set {
            guard newValue == nil else { return }
            dismissReadAloudError()
            dismissPlaybackError()
        }
    }

    @MainActor
    public func beginReadAloudPreparation() -> UUID? {
        guard !isPreparingReadAloud else { return nil }
        playbackInteractionRevision &+= 1
        let id = UUID()
        readAloudPreparationID = id
        readAloudPreparationState = .preparing
        return id
    }

    public func isCurrentReadAloudPreparation(_ id: UUID) -> Bool {
        readAloudPreparationID == id && isPreparingReadAloud
    }

    @MainActor
    public func completeReadAloudPreparation(_ id: UUID) {
        guard readAloudPreparationID == id else { return }
        playbackInteractionRevision &+= 1
        readAloudPreparationID = nil
        readAloudPreparationState = .idle
    }

    @MainActor
    public func failReadAloudPreparation(_ id: UUID, message: String) {
        guard readAloudPreparationID == id else { return }
        playbackInteractionRevision &+= 1
        readAloudPreparationID = nil
        readAloudPreparationState = .failed(message)
    }

    @MainActor
    public func cancelReadAloudPreparation() {
        if readAloudPreparationID != nil { playbackInteractionRevision &+= 1 }
        readAloudPreparationID = nil
        readAloudPreparationState = .idle
    }

    @MainActor
    public func dismissReadAloudError() {
        guard readAloudErrorMessage != nil else { return }
        readAloudPreparationState = .idle
    }

    @MainActor
    public func reportPlaybackFailure(_ failure: ReaderPlaybackFailure) {
        playbackFailure = failure
    }

    @MainActor
    public func reportPlaybackError(_ message: String) {
        playbackFailure = playbackSource == .aiTextToSpeech
            ? .readAloudContinuation(message)
            : .recordedAudio(message)
    }

    @MainActor
    public func dismissPlaybackError() {
        playbackFailure = nil
    }

    @MainActor
    public func recordLookupRecordedAudioSuspension(wasPlaying: Bool) {
        guard !isRecordedAudioSuspendedForLookup else { return }
        playbackInteractionRevision &+= 1
        isRecordedAudioSuspendedForLookup = true
        shouldResumeRecordedAudioAfterLookupDismissal = wasPlaying
    }

    @MainActor
    public func consumeLookupRecordedAudioResumeRequest() -> Bool {
        if isRecordedAudioSuspendedForLookup { playbackInteractionRevision &+= 1 }
        let shouldResume = isRecordedAudioSuspendedForLookup && shouldResumeRecordedAudioAfterLookupDismissal
        isRecordedAudioSuspendedForLookup = false
        shouldResumeRecordedAudioAfterLookupDismissal = false
        return shouldResume
    }

    @MainActor
    public func cancelLookupRecordedAudioSuspension() {
        if isRecordedAudioSuspendedForLookup { playbackInteractionRevision &+= 1 }
        isRecordedAudioSuspendedForLookup = false
        shouldResumeRecordedAudioAfterLookupDismissal = false
    }

    /// The native lookup sidecar identifies a sentence, while the speech queue
    /// may omit that sentence. Keep the current position in that case.
    @MainActor
    public func suspendAITTSForLookup(sentenceIdentifier: String?) -> Bool {
        guard playbackSource == .aiTextToSpeech, isMediaPlayerPresented, hasPreparedAITTS else {
            return false
        }
        let shouldResume = isPlaying || shouldResumeAITTSAfterAudioInterruption
        if let sentenceIdentifier, !sentenceIdentifier.isEmpty,
           ttsSentenceIdentifierToIndex[sentenceIdentifier] != nil {
            // A seek clears interruption intent. Save it before moving.
            recordLookupAITTSSuspension(wasPlaying: shouldResume)
            seekAITTS(toSentenceIdentifier: sentenceIdentifier, shouldPlay: false)
            return true
        }
        guard shouldResume else { return false }
        recordLookupAITTSSuspension(wasPlaying: true)
        if isPlaying {
            playbackInteractionRevision &+= 1
            if isPreparingReadAloud { cancelReadAloudPreparation() }
            pauseAITTSPlayback()
        }
        return true
    }

    @MainActor
    public func recordLookupAITTSSuspension(wasPlaying: Bool) {
        guard !isAITTSSuspendedForLookup else { return }
        playbackInteractionRevision &+= 1
        isAITTSSuspendedForLookup = true
        shouldResumeAITTSAfterLookupDismissal = wasPlaying
    }

    @MainActor
    public func consumeLookupAITTSResumeRequest() -> Bool {
        if isAITTSSuspendedForLookup { playbackInteractionRevision &+= 1 }
        let shouldResume = isAITTSSuspendedForLookup && shouldResumeAITTSAfterLookupDismissal
        isAITTSSuspendedForLookup = false
        shouldResumeAITTSAfterLookupDismissal = false
        guard isReadAloudAudioInterruptionActive else { return shouldResume }
        if shouldResume { shouldResumeAITTSAfterAudioInterruption = true }
        return false
    }

    @MainActor
    public func cancelLookupAITTSSuspension() {
        if isAITTSSuspendedForLookup { playbackInteractionRevision &+= 1 }
        isAITTSSuspendedForLookup = false
        shouldResumeAITTSAfterLookupDismissal = false
    }

    public func hasPlayableMediaForCurrentSource(
        contentVoiceAudioURLs: [URL],
        hasLoadedRecordedMedia: Bool,
        currentRecordedMediaURL: URL?
    ) -> Bool {
        switch playbackSource {
        case .recordedAudio:
            return hasLoadedRecordedMedia
                || currentRecordedMediaURL.map(ReaderRecordedAudioFormat.isPlaybackCandidate) == true
                || hasRecordedAudio
                || contentVoiceAudioURLs.contains(where: ReaderRecordedAudioFormat.isPlaybackCandidate)
        case .aiTextToSpeech:
            return hasPreparedAITTS
        }
    }

    @MainActor
    public func onNavigationCommitted(content: any ReaderContentProtocol, newState: WebViewState, startsNewDocument: Bool = true) async throws {
        let incomingContentKey = content.compoundKey
        let beginsNewPlaybackLoad = startsNewDocument || currentContentKey != incomingContentKey
        let initialRestoreMatchesCurrentLoad = initialRestorePresentation.map {
            $0.contentKey == incomingContentKey && $0.contentLoadID == currentContentLoadID
        } ?? false
        let preservesInitialRestorePresentation = initialRestoreMatchesCurrentLoad
            && isMediaPlayerPresented
            && playbackSource == .recordedAudio
        let suppressesAutoOpenAfterInitialRestoreDismissal = initialRestoreMatchesCurrentLoad
            && initialRestorePresentation?.interactionRevision != playbackInteractionRevision
            && !isMediaPlayerPresented
        // A non-new-document loader callback must not consume this marker. The
        // same marker also identifies the playback load prepared before the
        // renderer's first commit, so beginning that commit must not withdraw
        // its already-visible presentation.
        if beginsNewPlaybackLoad && !initialRestoreMatchesCurrentLoad {
            initialRestorePresentation = nil
            beginPlaybackContentLoad(contentKey: incomingContentKey, contentURL: content.url)
        }
        let voiceAudioURLs = content.playableVoiceAudioURLs
        if voiceAudioURLs.isEmpty, content.hasAuthoredVoiceAudio {
            if !audioURLs.isEmpty { audioURLs = [] }
            if playbackSource == .recordedAudio {
                cancelAutoplayRequest(reason: "navigation.unsupportedRecordedAudio")
                cancelLookupRecordedAudioSuspension()
                dismissPlaybackError()
                isPlaying = false
                isMediaPlayerPresented = false
            }
        }
        if !beginsNewPlaybackLoad {
            // A transient loader/render can omit metadata. Preserve the active
            // queue and the user's open/closed presentation within this article.
            if !voiceAudioURLs.isEmpty, voiceAudioURLs != audioURLs {
                audioURLs = voiceAudioURLs
            }
            return
        }
        if !newState.pageURL.isNativeReaderView, newState.pageURL.host != nil, !newState.pageURL.isFileURL {
            // The restored load can also pass through a stage with missing
            // metadata before the reader finishes rendering.
            if voiceAudioURLs != audioURLs,
               !voiceAudioURLs.isEmpty || !initialRestoreMatchesCurrentLoad {
                audioURLs = voiceAudioURLs
            }
            // The restored presentation was selected before the first
            // document commit. Keep it visible without a close/reopen
            // transition, regardless of the saved auto-open preference.
            if !preservesInitialRestorePresentation {
                if !suppressesAutoOpenAfterInitialRestoreDismissal,
                   !voiceAudioURLs.isEmpty, content.autoOpenMediaPlayer {
#if DEBUG
                    if !isMediaPlayerPresented {
                    }
#endif
                    isMediaPlayerPresented = true
                } else if playbackSource == .recordedAudio, isMediaPlayerPresented {
                    cancelAutoplayRequest(reason: "navigation.noRecordedAudio")
                    isMediaPlayerPresented = false
                }
            }
        } else if newState.pageURL.isNativeReaderView {
            if isMediaPlayerPresented {
                isMediaPlayerPresented = false
            }
            if voiceAudioURLs != audioURLs {
                audioURLs = voiceAudioURLs
            }
            stopAITTSPlayback(clearQueue: true)
        }
        if beginsNewPlaybackLoad && initialRestoreMatchesCurrentLoad {
            // The first matching physical commit has consumed restoration's
            // one-shot protection. Later reloads must retire this load.
            initialRestorePresentation = nil
            didPreserveInitialRestoreDocumentCommit = false
        }
    }

    @MainActor
    public func requestAutoplay() {
        playbackInteractionRevision &+= 1
        let token = UUID()
        autoplayRequestToken = token
        mediaDebugPrint(
            "# READALOUD autoplay.request",
            "source=\(playbackSource.rawValue)",
            "token=\(token.uuidString)"
        )
    }

    @MainActor
    public func cancelAutoplayRequest(reason: String) {
        guard let token = autoplayRequestToken else { return }
        autoplayRequestToken = nil
        mediaDebugPrint(
            "# READALOUD autoplay.cancel",
            "source=\(playbackSource.rawValue)",
            "token=\(token.uuidString)",
            "reason=\(reason)"
        )
    }

    @MainActor
    @discardableResult
    public func consumeAutoplayRequestIfMatches(_ token: UUID) -> Bool {
        let didMatch = autoplayRequestToken == token
        if didMatch {
            autoplayRequestToken = nil
        }
        mediaDebugPrint(
            "# READALOUD autoplay.consume",
            "source=\(playbackSource.rawValue)",
            "token=\(token.uuidString)",
            "didMatch=\(didMatch)"
        )
        return didMatch
    }

    @MainActor
    public func presentRecordedAudio(autoplay: Bool) {
        mediaDebugPrint(
            "# READALOUD present.recorded",
            "autoplay=\(autoplay)",
            "hasRecordedAudio=\(hasRecordedAudio)"
        )
        transitionToRecordedAudioPresentation(reason: "presentRecordedAudio")
        persistAutoOpenMediaPlayerIfNeeded()
        if autoplay {
            requestAutoplay()
        }
    }

    @MainActor
    public func transitionToRecordedAudioPresentation(reason: String) {
        if autoplayRequestToken != nil {
            cancelAutoplayRequest(reason: "recordedTransition.\(reason)")
        }
        if playbackSource != .recordedAudio {
            stopAITTSIfNeeded()
        }
        playbackSource = .recordedAudio
        isMediaPlayerPresented = true
        mediaDebugPrint(
            "# READALOUD present.recorded.transition",
            "reason=\(reason)",
            "hasRecordedAudio=\(hasRecordedAudio)",
            "hasPreparedAITTS=\(hasPreparedAITTS)"
        )
    }

    /// Primes restored recorded-audio controls from a local content record
    /// before the first reader sheet is shown. This never requests autoplay.
    @discardableResult
    public func prepareInitialRestoreRecordedAudio(
        contentKey: String,
        contentURL: URL,
        audioURLs: [URL]
    ) -> Bool {
        let audioURLs = audioURLs.filter(ReaderRecordedAudioFormat.isPlaybackCandidate)
        guard !audioURLs.isEmpty,
              currentContentKey == nil || currentContentKey == contentKey,
              !isMediaPlayerPresented || playbackSource == .recordedAudio else {
            return false
        }
        beginPlaybackContentLoad(contentKey: contentKey, contentURL: contentURL)
        self.audioURLs = audioURLs
        transitionToRecordedAudioPresentation(reason: "initialReaderRestore")
        initialRestorePresentation = (
            contentKey: contentKey,
            contentLoadID: currentContentLoadID,
            interactionRevision: playbackInteractionRevision
        )
        didPreserveInitialRestoreDocumentCommit = false
        return true
    }

    /// Protects the exact first physical document commit for a locally restored
    /// article. The following same-URL reload is a new playback load.
    @MainActor
    public func preserveInitialRestoreForFirstDocumentCommit(at url: URL) -> Bool {
        guard !didPreserveInitialRestoreDocumentCommit,
              let initialRestorePresentation,
              initialRestorePresentation.contentKey == currentContentKey,
              initialRestorePresentation.contentLoadID == currentContentLoadID,
              let currentContentURL,
              currentContentURL.matchesReaderURL(url) else {
            return false
        }
        didPreserveInitialRestoreDocumentCommit = true
        return true
    }

    @MainActor
    public func transitionToReadAloudPresentation() {
        cancelAutoplayRequest(reason: "readAloudTransition")
        playbackSource = .aiTextToSpeech
        isMediaPlayerPresented = true
        playbackFailure = nil
    }

    @MainActor
    public func closePlaybackPresentation() {
        cancelAutoplayRequest(reason: "closePlaybackPresentation")
        if playbackSource == .aiTextToSpeech {
            stopAITTSIfNeeded()
        }
        isReadAloudAudioInterruptionActive = false
        shouldResumeAITTSAfterAudioInterruption = false
        isPlaying = false
        isMediaPlayerPresented = false
    }

    @MainActor
    public func pauseReadAloudForBackgroundIfNeeded() {
        cancelActiveReadAloudPreparationForSystemPause()
        guard playbackSource == .aiTextToSpeech else { return }
        suspendReadAloudForSystemPause()
    }

    @MainActor
    public func persistAutoOpenMediaPlayerIfNeeded() {
        guard let currentContentURL else { return }
        Task { @RealmBackgroundActor in
            do {
                try await ReaderContentLoader.updateContent(url: currentContentURL) { object in
                    guard !object.autoOpenMediaPlayer else { return false }
                    object.autoOpenMediaPlayer = true
                    return true
                }
            } catch {
            }
        }
    }

    @MainActor
    @discardableResult
    public func presentAITTS(
        utterances: [ReaderTTSUtterance],
        preferredLanguage: String = "ja-JP",
        ebookSectionIndex: Int? = nil,
        startSentenceIdentifier: String? = nil,
        autoplay: Bool
    ) -> Bool {
        mediaDebugPrint(
            "# READALOUD present.ai",
            "incomingUtteranceCount=\(utterances.count)",
            "preferredLanguage=\(preferredLanguage)",
            "autoplay=\(autoplay)"
        )
        guard configureAITTSQueue(utterances: utterances, preferredLanguage: preferredLanguage) else {
            mediaDebugPrint("# READALOUD present.ai.rejected", "reason=queueConfigurationFailed")
            return false
        }
        transitionToReadAloudPresentation()
        ttsPreparedEbookSectionIndex = ebookSectionIndex
        // Resolve before enqueueing anything. Seeking after autoplay can leak
        // the beginning of the chapter and interrupts the new speech queue.
        if let startSentenceIdentifier, let index = ttsSentenceIdentifierToIndex[startSentenceIdentifier] {
            ttsCurrentUtteranceIndex = index
            updateAITTSProgress()
        } else {
            restoreReadAloudPositionIfAvailable()
        }
        if autoplay {
            mediaDebugPrint("# LISTEN ai.autoplay.direct")
            playAITTS()
        }
        mediaDebugPrint(
            "# READALOUD present.ai.ready",
            "queueCount=\(ttsUtteranceCount)",
            "source=\(playbackSource.rawValue)"
        )
        return true
    }

    @MainActor
    @discardableResult
    public func configureAITTSQueue(
        utterances: [ReaderTTSUtterance],
        preferredLanguage: String = "ja-JP"
    ) -> Bool {
        var seenSentenceIdentifiers = Set<String>()
        let normalized = utterances.compactMap { utterance -> ReaderTTSUtterance? in
            let trimmedIdentifier = utterance.sentenceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedText = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedIdentifier.isEmpty, !trimmedText.isEmpty else { return nil }
            guard seenSentenceIdentifiers.insert(trimmedIdentifier).inserted else { return nil }
            return ReaderTTSUtterance(sentenceIdentifier: trimmedIdentifier, text: trimmedText)
        }
        guard !normalized.isEmpty else {
            mediaDebugPrint(
                "# READALOUD ai.queue.invalid",
                "incomingUtteranceCount=\(utterances.count)",
                "normalizedUtteranceCount=\(normalized.count)"
            )
            stopAITTSPlayback(clearQueue: true)
            return false
        }
        stopAITTSPlayback(clearQueue: true)
        ttsQueueGeneration &+= 1
        didPublishCompletionForCurrentQueue = false
        ttsUtterances = normalized
        ttsSentenceIdentifierToIndex = Dictionary(
            uniqueKeysWithValues: normalized.enumerated().map { ($0.element.sentenceIdentifier, $0.offset) }
        )
        ttsUtteranceCount = normalized.count
        ttsVoiceLanguage = preferredLanguage
        hasPreparedAITTS = true
        ttsCurrentUtteranceIndex = 0
        ttsCurrentCharacterRange = nil
        publishTTSProgress(
            value: 0,
            upperBound: max(Double(normalized.count), 1),
            sentenceIdentifier: normalized.first?.sentenceIdentifier,
            sentenceText: normalized.first?.text
        )
        mediaDebugPrint(
            "# READALOUD ai.queue.ready",
            "utteranceCount=\(normalized.count)",
            "preferredLanguage=\(preferredLanguage)",
            "generation=\(ttsQueueGeneration)"
        )
        return true
    }

    @MainActor
    public func clearAITTSPlaybackQueue() {
        stopAITTSPlayback(clearQueue: true)
    }

    @MainActor
    public func invalidateReadAloudForEbookSectionChange(_ sectionIndex: Int) {
        guard playbackSource == .aiTextToSpeech,
              let preparedSectionIndex = ttsPreparedEbookSectionIndex,
              preparedSectionIndex != sectionIndex
        else { return }
        stopAITTSPlayback(clearQueue: true)
        isMediaPlayerPresented = false
    }

    @MainActor
    public func toggleAITTSPlayPause() {
        if isPlaying {
            pauseAITTS()
        } else {
            playAITTS(allowInterruptionRecovery: true)
        }
    }

    @MainActor
    public func playAITTS() {
        playAITTS(allowInterruptionRecovery: false)
    }

    @MainActor
    public func playAITTS(allowInterruptionRecovery: Bool) {
        if isReadAloudAudioInterruptionActive {
            guard allowInterruptionRecovery else {
                mediaDebugPrint("# READALOUD ai.play.skip", "reason=audioInterruptionActive")
                return
            }
            guard hasPreparedAITTS, !ttsUtterances.isEmpty else {
                mediaDebugPrint("# READALOUD ai.play.skip", "reason=queueNotPrepared")
                return
            }
            // iOS does not guarantee an interruption-ended notification. Allow
            // explicit user-initiated playback to probe session activation and
            // clear a stale hold only when the audio session activates cleanly.
            guard activateReadAloudAudioSession(ignoringInterruption: true) else {
                mediaDebugPrint("# READALOUD ai.play.skip", "reason=audioInterruptionStillActive")
                return
            }
            isReadAloudAudioInterruptionActive = false
        }
        shouldResumeAITTSAfterAudioInterruption = false
        guard hasPreparedAITTS else {
            mediaDebugPrint("# READALOUD ai.play.skip", "reason=queueNotPrepared")
            return
        }
        guard !ttsUtterances.isEmpty else {
            mediaDebugPrint("# READALOUD ai.play.skip", "reason=emptyQueue")
            return
        }
        playbackInteractionRevision &+= 1
        // An explicit replay supersedes a pending next-section preparation.
        // A prepared result also retires its own request at this playback
        // handoff; cancellation after that handoff cannot undo the new queue.
        cancelReadAloudPreparation()
        if readAloudController.isPaused && !needsReadAloudQueueRebuild {
            guard activateReadAloudAudioSession(), let lease = readAloudAudioSessionLease else {
                isPlaying = false
                return
            }
            let revision = playbackInteractionRevision
            let didContinue = readAloudController.continueSpeaking()
            guard ownsReadAloudPlayback(lease, revision: revision) else { return }
            if didContinue {
                if shouldEnqueueSpeechSynthesizerUtterances {
                    fillAITTSQueueWindow()
                }
                guard ownsReadAloudPlayback(lease, revision: revision) else { return }
                isPlaying = true
                registerPlaybackStart(contentKey: currentContentKey, contentLoadID: currentContentLoadID)
                mediaDebugPrint("# READALOUD ai.play.resumed")
                return
            }
            needsReadAloudQueueRebuild = true
            mediaDebugPrint("# READALOUD ai.play.resumeFailed.fallbackRebuild")
        }
        let upperBound = max(ttsProgressUpperBound, 1)
        if ttsProgressValue >= upperBound {
            ttsCurrentUtteranceIndex = 0
            ttsCurrentCharacterRange = nil
            updateAITTSProgress()
            mediaDebugPrint("# READALOUD ai.play.restartFromBeginning", "upperBound=\(upperBound)")
        }
        mediaDebugPrint(
            "# READALOUD ai.play.begin",
            "startIndex=\(ttsCurrentUtteranceIndex)",
            "queueCount=\(ttsUtterances.count)"
        )
        beginSpeakingFromCurrentUtterance()
    }

    @MainActor
    public func pauseAITTS() {
        playbackInteractionRevision &+= 1
        // Pause withdraws an outstanding section/initial preparation even when
        // no utterance is speaking yet. Its late result must not autoplay.
        cancelReadAloudPreparation()
        revokeReadAloudResumeIntent()
        pauseAITTSPlayback()
    }

    private func cancelActiveReadAloudPreparationForSystemPause() {
        guard isPreparingReadAloud else { return }
        cancelReadAloudPreparation()
    }

    private func revokeReadAloudResumeIntent() {
        if isAITTSSuspendedForLookup { cancelLookupAITTSSuspension() }
        shouldResumeAITTSAfterAudioInterruption = false
        // The completed chapter's UI observer may still be waiting to run.
        if ttsPlaybackCompletedQueueGeneration != nil { ttsPlaybackCompletedQueueGeneration = nil }
    }

    private func suspendReadAloudForSystemPause() {
        playbackInteractionRevision &+= 1
        revokeReadAloudResumeIntent()
        pauseAITTSPlayback()
    }

    private func pauseAITTSPlayback() {
        // Withdraw callback authority before native pause/stop can synchronously
        // call the delegate. Keep the physical session active until that call
        // returns, then release the detached lease.
        let lease = readAloudAudioSessionLease
        readAloudAudioSessionLease = nil
        defer { releaseReadAloudAudioSessionLease(lease) }
        let generation = nativeAITTSQueueGeneration
        if isPlaying { isPlaying = false }
        // A playback observer can synchronously install a different queue.
        guard nativeAITTSQueueGeneration == generation, readAloudAudioSessionLease == nil else {
            if !isPlaying, readAloudAudioSessionLease != nil { isPlaying = true }
            return
        }
        persistReadAloudPosition()

        let nativeQueuePaused = readAloudController.isPaused
            || (readAloudController.isSpeaking && readAloudController.pauseSpeaking(at: .immediate))
        guard nativeAITTSQueueGeneration == generation, readAloudAudioSessionLease == nil else { return }
        if !nativeQueuePaused && (!nativeSpeechPositions.isEmpty || needsReadAloudQueueRebuild) {
            // Some synthesizer states cannot be paused (for example, speech
            // queued but not started). Retire native callbacks while keeping
            // the prepared logical queue available for a later explicit play.
            stopAITTSSynthesizerForQueueSwap()
            needsReadAloudQueueRebuild = true
        }
        mediaDebugPrint("# READALOUD ai.pause")
    }

    @MainActor
    public func stopAITTSIfNeeded() {
        stopAITTSPlayback(clearQueue: false)
    }

    private func estimatedSpeechDuration(at index: Int, speed: Double) -> Double {
        let charactersPerSecond = ttsVoiceLanguage.lowercased().hasPrefix("ja") ? 6.0 : 15.0
        return (Double(ttsUtterances[index].text.count) / charactersPerSecond + 0.2) / speed
    }

    private var speechSpeedMultiplier: Double {
        ReaderReadAloudSettings.speed(for: Double(configuredReadAloudRate())).multiplier
    }

    public func canSkipAITTSForward(bySeconds seconds: Double, rate: Double? = nil) -> Bool {
        guard seconds.isFinite, seconds > 0, hasPreparedAITTS,
              ttsUtterances.indices.contains(ttsCurrentUtteranceIndex) else { return false }
        if ttsCurrentUtteranceIndex + 1 < ttsUtterances.count { return true }
        let speed = rate.map { ReaderReadAloudSettings.speed(for: $0).multiplier } ?? speechSpeedMultiplier
        let duration = estimatedSpeechDuration(at: ttsCurrentUtteranceIndex, speed: speed)
        return (ttsProgressUpperBound - ttsProgressValue) * duration > seconds
    }

    /// Walk only the sentences crossed by the skip. A long sentence, even
    /// the last one, can contain several independent fifteen-second jumps.
    public func skipAITTS(bySeconds seconds: Double, shouldPlay: Bool) {
        guard seconds.isFinite, seconds != 0, hasPreparedAITTS,
              ttsUtterances.indices.contains(ttsCurrentUtteranceIndex) else { return }
        if seconds > 0 {
            guard canSkipAITTSForward(bySeconds: seconds) else { return }
        } else if ttsProgressValue <= 0 { return }

        let speed = speechSpeedMultiplier
        var index = ttsCurrentUtteranceIndex
        var duration = estimatedSpeechDuration(at: index, speed: speed)
        var remaining = seconds + (ttsProgressValue - Double(index)) * duration
        while remaining >= duration && index + 1 < ttsUtterances.count {
            remaining -= duration
            index += 1
            duration = estimatedSpeechDuration(at: index, speed: speed)
        }
        while remaining < 0 && index > 0 {
            index -= 1
            duration = estimatedSpeechDuration(at: index, speed: speed)
            remaining += duration
        }
        // Prefer complete sentences near a boundary. Overshooting the queue
        // still plays the last sentence instead of publishing a completion.
        if remaining >= duration || remaining <= 0.5 {
            seekAITTS(toUtteranceIndex: index, shouldPlay: shouldPlay)
        } else if duration - remaining <= 0.5 && index + 1 < ttsUtterances.count {
            seekAITTS(toUtteranceIndex: index + 1, shouldPlay: shouldPlay)
        } else {
            seekAITTS(toUtteranceIndex: index, fraction: remaining / duration, shouldPlay: shouldPlay)
        }
    }

    public func refreshAITTSSpeechRate() {
        guard playbackSource == .aiTextToSpeech, hasPreparedAITTS,
              !isPreparingReadAloud, ttsPlaybackCompletedQueueGeneration == nil,
              !nativeSpeechPositions.isEmpty else { return }
        if isPlaying {
            playbackInteractionRevision &+= 1
            beginSpeakingFromCurrentUtterance()
        } else {
            // Invalidate the paused native window without consuming lookup or
            // audio-interruption resume intent. Play will rebuild at the new rate.
            stopAITTSSynthesizerForQueueSwap()
            needsReadAloudQueueRebuild = true
        }
    }

    @MainActor
    public func seekAITTS(toProgressValue value: Double, shouldPlay: Bool) {
        guard value.isFinite, !ttsUtterances.isEmpty else { return }
        let upperBound = max(ttsProgressUpperBound, 1)
        let clamped = min(max(value, 0), upperBound)
        let endScrubEpsilon = 0.001
        if clamped >= (upperBound - endScrubEpsilon) {
            seekAITTSToEnd()
            return
        }
        let boundedIndex = min(max(Int(floor(clamped)), 0), ttsUtterances.count - 1)
        seekAITTS(toUtteranceIndex: boundedIndex, fraction: clamped - Double(boundedIndex), shouldPlay: shouldPlay)
    }

    /// A viewport observation is less precise than the synthesizer's word
    /// cursor and cannot withdraw a pending resume or chapter continuation.
    @MainActor
    public func alignAITTSWithReadingPosition(_ sentenceIdentifier: String) {
        guard playbackSource == .aiTextToSpeech, isMediaPlayerPresented, hasPreparedAITTS,
              !isPreparingReadAloud, ttsPlaybackCompletedQueueGeneration == nil,
              !isAITTSSuspendedForLookup, !isReadAloudAudioInterruptionActive,
              sentenceIdentifier != ttsCurrentSentenceIdentifier else { return }
        seekAITTS(toSentenceIdentifier: sentenceIdentifier, shouldPlay: isPlaying)
    }

    @MainActor
    public func seekAITTS(toSentenceIdentifier sentenceIdentifier: String, shouldPlay: Bool) {
        guard let index = ttsSentenceIdentifierToIndex[sentenceIdentifier] else { return }
        seekAITTS(toUtteranceIndex: index, shouldPlay: shouldPlay)
    }

    @MainActor
    public func isCurrentPlaybackContent(contentKey: String?, contentLoadID: UUID) -> Bool {
        contentKey != nil && contentKey == currentContentKey && contentLoadID == currentContentLoadID
    }

    @MainActor
    public func registerPlaybackStart(contentKey: String?, contentLoadID: UUID) {
        guard isCurrentPlaybackContent(contentKey: contentKey, contentLoadID: contentLoadID) else { return }
        hasStartedPlaybackForCurrentContent = true
    }

    @MainActor
    func beginPlaybackContentLoad(contentKey: String, contentURL: URL) {
        invalidatePlaybackForDocumentLoad()
        currentContentKey = contentKey
        currentContentURL = contentURL
    }

    /// Automatic reprocessing retains the article's native playback session.
    /// The exact dispatched navigator intent prevents a later same-URL reload
    /// from inheriting this permission.
    @MainActor
    public func retainPlaybackForAutomaticRefresh(
        contentKey: String, navigator: WebViewNavigator,
        contentIsCurrent: @escaping @Sendable () -> Bool
    ) {
        guard isCurrentPlaybackContent(contentKey: contentKey, contentLoadID: currentContentLoadID),
              contentIsCurrent(), let issued = navigator.issuedNavigationIdentity else { return }
        automaticRefreshPlayback = (contentKey, currentContentLoadID, issued, contentIsCurrent)
    }

    @MainActor
    func isAutomaticPlaybackRefresh(contentKey: String?, navigator: WebViewNavigator) -> Bool {
        guard let refresh = automaticRefreshPlayback else { return false }
        return refresh.contentKey == contentKey
            && isCurrentPlaybackContent(contentKey: contentKey, contentLoadID: refresh.loadID)
            && navigator.isCurrent(refresh.intent) && refresh.contentIsCurrent()
    }

    @MainActor
    func consumeAutomaticPlaybackRefresh(contentKey: String?, navigator: WebViewNavigator) -> Bool {
        let preservesPlayback = isAutomaticPlaybackRefresh(contentKey: contentKey, navigator: navigator)
        automaticRefreshPlayback = nil
        return preservesPlayback
    }

    @MainActor
    public func invalidatePlaybackForDocumentLoad() {
        if playbackSource == .aiTextToSpeech, isPlaying { persistReadAloudPosition() }
        initialRestorePresentation = nil
        didPreserveInitialRestoreDocumentCommit = false
        automaticRefreshPlayback = nil
        currentContentLoadID = UUID()
        currentContentKey = nil
        currentContentURL = nil
        audioURLs = []
        isMediaPlayerPresented = false
        isPlaying = false
        isReadAloudAudioInterruptionActive = false
        shouldResumeAITTSAfterAudioInterruption = false
        resetPlaybackStateForIncomingContent()
    }

    @MainActor
    private func seekAITTS(toUtteranceIndex index: Int, fraction: Double = 0, shouldPlay: Bool) {
        guard !ttsUtterances.isEmpty else { return }
        playbackInteractionRevision &+= 1
        shouldResumeAITTSAfterAudioInterruption = false
        // A valid seek is a newer playback intent, including a seek back to
        // this sentence. An older section advance must not replace it.
        cancelReadAloudPreparation()
        ttsPlaybackCompletedQueueGeneration = nil
        let boundedIndex = min(max(index, 0), ttsUtterances.count - 1)
        ttsCurrentUtteranceIndex = boundedIndex
        let text = ttsUtterances[boundedIndex].text
        let offset = ReaderTTSProgressEvaluator.wordStart(in: text, fraction: fraction)
        ttsCurrentCharacterRange = offset == 0 ? nil : NSRange(location: offset, length: 0)
        updateAITTSProgress()
        persistReadAloudPosition()

        if shouldPlay {
            beginSpeakingFromCurrentUtterance()
        } else {
            stopAITTSSynthesizerForQueueSwap()
            deactivateReadAloudAudioSession()
            isPlaying = false
        }
    }

    @MainActor
    private func seekAITTSToEnd() {
        guard !ttsUtterances.isEmpty else { return }
        playbackInteractionRevision &+= 1
        shouldResumeAITTSAfterAudioInterruption = false
        cancelReadAloudPreparation()
        ttsPlaybackCompletedQueueGeneration = nil
        let lastIndex = ttsUtterances.count - 1
        ttsCurrentUtteranceIndex = lastIndex
        let utterance = ttsUtterances[lastIndex]
        ttsCurrentCharacterRange = NSRange(location: utterance.text.utf16.count, length: 0)
        stopAITTSSynthesizerForQueueSwap()
        deactivateReadAloudAudioSession()
        isPlaying = false
        updateAITTSProgress(forceEndOfUtterance: true)
        clearPersistedReadAloudPosition()
    }

    @MainActor
    private func beginSpeakingFromCurrentUtterance() {
        guard !ttsUtterances.isEmpty else { return }
        // Replaying or rewinding a configured queue starts another speech
        // cycle. It must still publish a distinct completion event.
        didPublishCompletionForCurrentQueue = false
        ttsPlaybackCompletedQueueGeneration = nil
        let startIndex = min(max(ttsCurrentUtteranceIndex, 0), ttsUtterances.count - 1)
        ttsCurrentUtteranceIndex = startIndex
        stopAITTSSynthesizerForQueueSwap()
        guard activateReadAloudAudioSession(), let lease = readAloudAudioSessionLease else {
            needsReadAloudQueueRebuild = readAloudController.isPaused
            isPlaying = false
            return
        }
        needsReadAloudQueueRebuild = false

        guard shouldEnqueueSpeechSynthesizerUtterances else {
            isPlaying = true
            registerPlaybackStart(contentKey: currentContentKey, contentLoadID: currentContentLoadID)
            updateAITTSProgress()
            mediaDebugPrint(
                "# READALOUD ai.speak.queued",
                "startIndex=\(startIndex)",
                "queuedCount=\(ttsUtterances.count - startIndex)",
                "language=\(ttsVoiceLanguage)",
                "missingPreferredVoice=false",
                "synthesizerQueueingEnabled=false"
            )
            return
        }

        let revision = playbackInteractionRevision
        nextAITTSUtteranceIndexToEnqueue = startIndex
        let voice = configuredReadAloudVoice()
        guard ownsReadAloudPlayback(lease, revision: revision) else { return }
        let hasMissingVoice = voice == nil
        fillAITTSQueueWindow(voice: voice)
        guard ownsReadAloudPlayback(lease, revision: revision) else { return }

        isPlaying = true
        // Real speech unlocks minimized controls from its owned didStart callback.
        updateAITTSProgress()
        persistReadAloudPosition()
        mediaDebugPrint(
            "# READALOUD ai.speak.queued",
            "startIndex=\(startIndex)",
            "queuedCount=\(nativeSpeechPositions.count)",
            "language=\(ttsVoiceLanguage)",
            "missingPreferredVoice=\(hasMissingVoice)",
            "synthesizerQueueingEnabled=true"
        )
    }

    @MainActor
    private func stopAITTSPlayback(clearQueue: Bool) {
        if playbackSource == .aiTextToSpeech, isPlaying { persistReadAloudPosition() }
        playbackInteractionRevision &+= 1
        revokeReadAloudResumeIntent()
        stopAITTSSynthesizerForQueueSwap()
        deactivateReadAloudAudioSession()
        isPlaying = false

        if clearQueue {
            ttsUtterances.removeAll()
            ttsSentenceIdentifierToIndex.removeAll()
            ttsUtteranceCount = 0
            ttsCurrentUtteranceIndex = 0
            ttsCurrentCharacterRange = nil
            publishTTSProgress(
                value: 0,
                upperBound: 1,
                sentenceIdentifier: nil,
                sentenceText: nil
            )
            hasPreparedAITTS = false
            ttsPreparedEbookSectionIndex = nil
            didPublishCompletionForCurrentQueue = false
        }
    }

    @MainActor
    private func updateAITTSProgress(forceEndOfUtterance: Bool = false) {
        let upperBound = max(Double(ttsUtterances.count), 1)
        guard !ttsUtterances.isEmpty else {
            publishTTSProgress(
                value: 0,
                upperBound: upperBound,
                sentenceIdentifier: nil,
                sentenceText: nil
            )
            return
        }
        let boundedIndex = min(max(ttsCurrentUtteranceIndex, 0), ttsUtterances.count - 1)
        let currentText = ttsUtterances[boundedIndex].text
        let locationFraction: Double
        if forceEndOfUtterance {
            locationFraction = 1
        } else {
            // AVSpeechSynthesizer reports NSRange values in UTF-16 code units.
            locationFraction = ReaderTTSProgressEvaluator.fraction(
                text: currentText,
                spokenRange: ttsCurrentCharacterRange
            )
        }
        // willSpeak announces the final word *before* it plays. Keep floor(progress)
        // on this sentence until didFinish advances it or the user seeks to the end.
        let boundary = Double(boundedIndex + 1)
        let absoluteProgress = forceEndOfUtterance
            ? boundary : min(Double(boundedIndex) + locationFraction, boundary.nextDown)
        let utterance = ttsUtterances[boundedIndex]
        publishTTSProgress(
            value: absoluteProgress,
            upperBound: upperBound,
            sentenceIdentifier: utterance.sentenceIdentifier,
            sentenceText: utterance.text
        )
    }

    private func publishTTSProgress(
        value: Double,
        upperBound: Double,
        sentenceIdentifier: String?,
        sentenceText: String?
    ) {
        // Zero-length ranges are internal seek and completion positions.
        let spoken = ttsCurrentCharacterRange.flatMap { $0.length > 0 ? $0 : nil }
        let presentation = ReaderTTSProgressPresentation(
            value: value,
            upperBound: upperBound,
            highlight: ReaderSpeechHighlight(sentenceIdentifier: sentenceIdentifier, utf16Range: spoken),
            sentenceText: sentenceText
        )
        guard presentation != ttsProgressPresentation else { return }
        ttsProgressPresentation = presentation
    }

    private var readAloudPositionStorageKey: String? {
        guard let currentContentKey else { return nil }
        let sectionComponent = ttsPreparedEbookSectionIndex.map(String.init) ?? "article"
        return "\(currentContentKey)|\(sectionComponent)"
    }

    private func persistReadAloudPosition() {
        guard let storageKey = readAloudPositionStorageKey, hasPreparedAITTS,
              ttsUtterances.indices.contains(ttsCurrentUtteranceIndex),
              ttsProgressValue < ttsProgressUpperBound else { return }
        // willSpeak advances the slider to the end of the announced word.
        // Resume from its start so an interruption never skips unheard text.
        let length = ttsUtterances[ttsCurrentUtteranceIndex].text.utf16.count
        let offset = ttsCurrentCharacterRange?.location ?? 0
        guard offset >= 0, offset < length else { return }
        var positions = Self.readAloudDefaults.dictionary(forKey: Self.readAloudPositionsKey) ?? [:]
        positions[storageKey] = Double(ttsCurrentUtteranceIndex) + Double(offset) / Double(length)
        Self.readAloudDefaults.set(positions, forKey: Self.readAloudPositionsKey)
    }

    private func restoreReadAloudPositionIfAvailable() {
        guard let storageKey = readAloudPositionStorageKey,
              let number = Self.readAloudDefaults.dictionary(forKey: Self.readAloudPositionsKey)?[storageKey] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !ttsUtterances.isEmpty
        else { return }
        let value = number.doubleValue
        guard value >= 0, let index = Int(exactly: value.rounded(.down)) else { return }
        ttsCurrentUtteranceIndex = min(index, ttsUtterances.count - 1)
        ttsCurrentCharacterRange = nil
        // Keep legacy integer positions and start the last sentence from the
        // beginning if the saved sentence no longer exists in a shorter queue.
        if index == ttsCurrentUtteranceIndex, value > Double(index) {
            let text = ttsUtterances[index].text as NSString
            let offset = Int(((value - Double(index)) * Double(text.length)).rounded())
            let start = text.rangeOfComposedCharacterSequence(at: min(offset, text.length - 1)).location
            ttsCurrentCharacterRange = NSRange(location: start, length: 0)
        }
        updateAITTSProgress()
    }

    private func clearPersistedReadAloudPosition() {
        guard let storageKey = readAloudPositionStorageKey else { return }
        var positions = Self.readAloudDefaults.dictionary(forKey: Self.readAloudPositionsKey) ?? [:]
        positions.removeValue(forKey: storageKey)
        Self.readAloudDefaults.set(positions, forKey: Self.readAloudPositionsKey)
    }

    @MainActor
    private func stopAITTSSynthesizerForQueueSwap() {
        // Retire obsolete callbacks before native stop can deliver them synchronously.
        nativeAITTSQueueGeneration &+= 1
        nativeSpeechPositions.removeAll(keepingCapacity: true)
        nextAITTSUtteranceIndexToEnqueue = 0
        needsReadAloudQueueRebuild = false
        _ = readAloudController.stopSpeaking(at: .immediate)
    }

    private func retireAITTSQueueForRebuild() {
        nativeSpeechPositions.removeAll(keepingCapacity: true)
        needsReadAloudQueueRebuild = true
    }

    private func ownsReadAloudPlayback(_ lease: any ReaderReadAloudAudioSessionLease, revision: UInt64) -> Bool {
        readAloudAudioSessionLease === lease && playbackInteractionRevision == revision
    }

    @MainActor
    private func fillAITTSQueueWindow(voice: AVSpeechSynthesisVoice? = nil) {
        guard let lease = readAloudAudioSessionLease else { return }
        let revision = playbackInteractionRevision
        let voice = voice ?? configuredReadAloudVoice()
        // Speaking can synchronously reenter the delegate or a transport command.
        while ownsReadAloudPlayback(lease, revision: revision),
              nativeSpeechPositions.count < aittsQueueWindowSize,
              nextAITTSUtteranceIndexToEnqueue < ttsUtterances.count {
            let index = nextAITTSUtteranceIndexToEnqueue
            nextAITTSUtteranceIndexToEnqueue += 1
            let text = ttsUtterances[index].text
            var offset = 0
            var speechText = text
            if index == ttsCurrentUtteranceIndex, let range = ttsCurrentCharacterRange,
               range.location > 0, range.location < text.utf16.count,
               let start = Range(NSRange(location: range.location, length: 0), in: text)?.lowerBound {
                offset = range.location
                speechText = String(text[start...])
            }
            let speechUtterance = AVSpeechUtterance(string: speechText)
            speechUtterance.voice = voice
            speechUtterance.rate = configuredReadAloudRate()
            nativeSpeechPositions[ObjectIdentifier(speechUtterance)] = (index, offset)
            readAloudController.speak(speechUtterance)
        }
    }

    private func configuredReadAloudVoice() -> AVSpeechSynthesisVoice? {
        let selectedIdentifier = Self.readAloudDefaults.string(
            forKey: ReaderReadAloudSettings.voiceIdentifierKey
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let configuration = ReaderReadAloudVoiceConfiguration(
            selectedIdentifier: selectedIdentifier,
            language: ttsVoiceLanguage
        )
        if cachedReadAloudVoiceConfiguration == configuration {
            return cachedReadAloudVoice
        }
        let voice = readAloudVoiceResolver(selectedIdentifier, ttsVoiceLanguage)
        cachedReadAloudVoiceConfiguration = configuration
        cachedReadAloudVoice = voice
        return voice
    }

    @objc nonisolated
    private func handleAvailableVoicesDidChange() {
        Task { @MainActor [weak self] in
            self?.cachedReadAloudVoiceConfiguration = nil
            self?.cachedReadAloudVoice = nil
        }
    }

    private func configuredReadAloudRate() -> Float {
        let defaults = Self.readAloudDefaults
        let storedRate = defaults.object(forKey: ReaderReadAloudSettings.rateKey) == nil
            ? ReaderReadAloudSettings.defaultRate
            : defaults.double(forKey: ReaderReadAloudSettings.rateKey)
        return Float(ReaderReadAloudSettings.normalizedRate(storedRate))
    }

    private func activateReadAloudAudioSession(ignoringInterruption: Bool = false) -> Bool {
        guard ignoringInterruption || !isReadAloudAudioInterruptionActive else { return false }
        guard readAloudAudioSessionLease == nil else { return true }
        do {
            readAloudAudioSessionLease = try readAloudAudioSessionLeaseFactory()
            return true
        } catch {
            mediaDebugPrint("# READALOUD audioSession.activate.failed", error.localizedDescription)
            return false
        }
    }

    private func deactivateReadAloudAudioSession() {
        guard let lease = readAloudAudioSessionLease else { return }
        readAloudAudioSessionLease = nil
        releaseReadAloudAudioSessionLease(lease)
    }

    private func releaseReadAloudAudioSessionLease(_ lease: (any ReaderReadAloudAudioSessionLease)?) {
        guard let lease else { return }
        do {
            try lease.release()
        } catch {
            mediaDebugPrint("# READALOUD audioSession.deactivate.failed", error.localizedDescription)
        }
    }

    func beginReadAloudAudioInterruption() {
        // Retire pre-interruption work before it can install and autoplay a new queue.
        if isPreparingReadAloud { cancelReadAloudPreparation() }
        guard !isReadAloudAudioInterruptionActive else { return }
        isReadAloudAudioInterruptionActive = true
        guard playbackSource == .aiTextToSpeech else { return }
        playbackInteractionRevision &+= 1
        shouldResumeAITTSAfterAudioInterruption = isPlaying
        pauseAITTSPlayback()
        isPlaying = false
    }

    func endReadAloudAudioInterruption(permitsResume: Bool) {
        guard isReadAloudAudioInterruptionActive else { return }
        isReadAloudAudioInterruptionActive = false
        if playbackSource == .aiTextToSpeech { playbackInteractionRevision &+= 1 }
        guard permitsResume else {
            // Lookup dismissal must not restore resume permission denied by the interruption.
            shouldResumeAITTSAfterAudioInterruption = false
            cancelLookupAITTSSuspension()
            return
        }
        let hasCurrentPlayback = shouldResumeAITTSAfterAudioInterruption
            && playbackSource == .aiTextToSpeech && isMediaPlayerPresented && hasPreparedAITTS
        guard hasCurrentPlayback else {
            shouldResumeAITTSAfterAudioInterruption = false
            return
        }
        if isAITTSSuspendedForLookup {
            // Keep the earlier playback intent behind the lookup until its dismissal.
            shouldResumeAITTSAfterLookupDismissal = true
            shouldResumeAITTSAfterAudioInterruption = false
            return
        }
        shouldResumeAITTSAfterAudioInterruption = false
        playAITTS()
    }

    /// The platform route notification and native regression tests share this
    /// transition. Initial preparation may still show the recorded source.
    func pauseReadAloudForDisconnectedRoute() {
        guard playbackSource == .aiTextToSpeech || isPreparingReadAloud else { return }
        cancelActiveReadAloudPreparationForSystemPause()
        guard playbackSource == .aiTextToSpeech else { return }
        suspendReadAloudForSystemPause()
    }

#if os(iOS)
    @objc nonisolated private func handleAudioSessionInterruption(_ notification: Notification) {
        let typeRawValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let optionsRawValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor [weak self] in
            guard let self,
                  let typeRawValue,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRawValue)
            else { return }
            switch type {
            case .began:
                self.beginReadAloudAudioInterruption()
            case .ended:
                self.endReadAloudAudioInterruption(permitsResume:
                    AVAudioSession.InterruptionOptions(rawValue: optionsRawValue).contains(.shouldResume))
            @unknown default:
                self.endReadAloudAudioInterruption(permitsResume: false)
            }
        }
    }

    @objc nonisolated private func handleAudioSessionRouteChange(_ notification: Notification) {
        let reasonRawValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        Task { @MainActor [weak self] in
            guard let self, let reasonRawValue,
                  AVAudioSession.RouteChangeReason(rawValue: reasonRawValue) == .oldDeviceUnavailable
            else { return }
            self.pauseReadAloudForDisconnectedRoute()
        }
    }
#endif

    @MainActor
    private func resetPlaybackStateForIncomingContent() {
        hasStartedPlaybackForCurrentContent = false
        isTemporarilySuspendedForLoading = false
        playbackFailure = nil
        playbackSource = .recordedAudio
        autoplayRequestToken = nil
        cancelLookupRecordedAudioSuspension()
        cancelLookupAITTSSuspension()
        cancelReadAloudPreparation()
        stopAITTSPlayback(clearQueue: true)
    }
}

private final class SpeechUtteranceLifetimeBox: @unchecked Sendable {
    let utterance: AVSpeechUtterance
    init(_ utterance: AVSpeechUtterance) {
        self.utterance = utterance
    }
}

extension ReaderMediaPlayerViewModel: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerDidStart(utterance: utterance)
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let textLength = utterance.speechString.count
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerDidStart(key: key, textLength: textLength)
                    }
                }
            }
        }
    }

    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerWillSpeakRange(characterRange, key: ObjectIdentifier(utterance))
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerWillSpeakRange(characterRange, key: key)
                    }
                }
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerDidPause(key: ObjectIdentifier(utterance))
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerDidPause(key: key)
                    }
                }
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerDidContinue(key: ObjectIdentifier(utterance))
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerDidContinue(key: key)
                    }
                }
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerDidFinish(
                    key: ObjectIdentifier(utterance),
                    utf16Count: utterance.speechString.utf16.count,
                    synthesizerIsSpeaking: synthesizer.isSpeaking
                )
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let utf16Count = utterance.speechString.utf16.count
            let isSpeaking = synthesizer.isSpeaking
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerDidFinish(
                            key: key,
                            utf16Count: utf16Count,
                            synthesizerIsSpeaking: isSpeaking
                        )
                    }
                }
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleSpeechSynthesizerDidCancel(
                    key: ObjectIdentifier(utterance),
                    synthesizerIsSpeaking: synthesizer.isSpeaking
                )
            }
        } else {
            let key = ObjectIdentifier(utterance)
            let isSpeaking = synthesizer.isSpeaking
            let utteranceBox = SpeechUtteranceLifetimeBox(utterance)
            DispatchQueue.main.async { [weak self] in
                withExtendedLifetime(utteranceBox) {
                    MainActor.assumeIsolated {
                        self?.handleSpeechSynthesizerDidCancel(
                            key: key,
                            synthesizerIsSpeaking: isSpeaking
                        )
                    }
                }
            }
        }
    }

    @MainActor
    private func handleSpeechSynthesizerDidStart(utterance: AVSpeechUtterance) {
        handleSpeechSynthesizerDidStart(
            key: ObjectIdentifier(utterance),
            textLength: utterance.speechString.count
        )
    }

    @MainActor
    private func handleSpeechSynthesizerDidStart(key: ObjectIdentifier, textLength: Int) {
        guard let (index, offset) = nativeSpeechPositions[key],
              readAloudAudioSessionLease != nil else { return }
        ttsDelegateProgressRevision &+= 1
        ttsCurrentUtteranceIndex = index
        if offset == 0 { ttsCurrentCharacterRange = nil }
        if !isPlaying {
            isPlaying = true
        }
        registerPlaybackStart(contentKey: currentContentKey, contentLoadID: currentContentLoadID)
        updateAITTSProgress()
        persistReadAloudPosition()
        mediaDebugPrint(
            "# READALOUD ai.delegate.didStart",
            "index=\(index)",
            "textLength=\(textLength)"
        )
    }

    @MainActor
    private func handleSpeechSynthesizerWillSpeakRange(_ characterRange: NSRange, key: ObjectIdentifier) {
        guard let (index, offset) = nativeSpeechPositions[key],
              readAloudAudioSessionLease != nil else { return }
        let length = ttsUtterances[index].text.utf16.count - offset
        guard characterRange.location >= 0, characterRange.location < length,
              characterRange.length >= 0, characterRange.length <= length - characterRange.location else { return }
        ttsDelegateProgressRevision &+= 1
        ttsCurrentUtteranceIndex = index
        ttsCurrentCharacterRange = NSRange(location: offset + characterRange.location, length: characterRange.length)
        if !isPlaying {
            isPlaying = true
        }
        registerPlaybackStart(contentKey: currentContentKey, contentLoadID: currentContentLoadID)
        updateAITTSProgress()
    }

    @MainActor
    private func handleSpeechSynthesizerDidPause(key: ObjectIdentifier) {
        guard nativeSpeechPositions[key] != nil else { return }
        isPlaying = false
        mediaDebugPrint("# READALOUD ai.delegate.didPause")
    }

    @MainActor
    private func handleSpeechSynthesizerDidContinue(key: ObjectIdentifier) {
        guard nativeSpeechPositions[key] != nil,
              readAloudAudioSessionLease != nil else { return }
        isPlaying = true
        registerPlaybackStart(contentKey: currentContentKey, contentLoadID: currentContentLoadID)
        mediaDebugPrint("# READALOUD ai.delegate.didContinue")
    }

    @MainActor
    private func handleSpeechSynthesizerDidFinish(
        key: ObjectIdentifier,
        utf16Count: Int,
        synthesizerIsSpeaking: Bool
    ) {
        guard let (index, offset) = nativeSpeechPositions[key] else { return }
        guard let lease = readAloudAudioSessionLease else {
            // The native queue consumed an utterance that the logical cursor
            // cannot acknowledge. Rebuild from that cursor on the next Play.
            retireAITTSQueueForRebuild()
            return
        }
        nativeSpeechPositions.removeValue(forKey: key)
        if index >= (ttsUtterances.count - 1) {
            ttsDelegateProgressRevision &+= 1
            shouldResumeAITTSAfterAudioInterruption = false
            ttsCurrentUtteranceIndex = max(ttsUtterances.count - 1, 0)
            ttsCurrentCharacterRange = NSRange(location: offset + utf16Count, length: 0)
            updateAITTSProgress(forceEndOfUtterance: true)
            isPlaying = false
            deactivateReadAloudAudioSession()
            if !didPublishCompletionForCurrentQueue {
                clearPersistedReadAloudPosition()
                didPublishCompletionForCurrentQueue = true
                ttsPlaybackCompletedQueueGeneration = ttsQueueGeneration
                ttsPlaybackCompletionGeneration &+= 1
            }
        } else {
            let generation = nativeAITTSQueueGeneration
            let revision = playbackInteractionRevision
            let delegateProgressRevision = ttsDelegateProgressRevision
            fillAITTSQueueWindow()
            guard ownsReadAloudPlayback(lease, revision: revision) else {
                if nativeAITTSQueueGeneration == generation, readAloudAudioSessionLease == nil {
                    retireAITTSQueueForRebuild()
                }
                return
            }
            // Synchronous delegate callbacks during speak() may already have
            // advanced the cursor or spoken range for utterance `index + 1`.
            if ttsDelegateProgressRevision == delegateProgressRevision {
                ttsDelegateProgressRevision &+= 1
                ttsCurrentUtteranceIndex = index + 1
                ttsCurrentCharacterRange = nil
                updateAITTSProgress()
                guard ownsReadAloudPlayback(lease, revision: revision) else { return }
                persistReadAloudPosition()
            }
        }
        mediaDebugPrint(
            "# READALOUD ai.delegate.didFinish",
            "index=\(index)",
            "remainingQueued=\(nativeSpeechPositions.count)",
            "isSpeaking=\(synthesizerIsSpeaking)"
        )
    }

    @MainActor
    private func handleSpeechSynthesizerDidCancel(
        key: ObjectIdentifier,
        synthesizerIsSpeaking: Bool
    ) {
        guard nativeSpeechPositions[key] != nil else {
            return
        }
        nativeSpeechPositions.removeValue(forKey: key)
        let cancelledLease = readAloudAudioSessionLease
        if cancelledLease == nil || (!readAloudController.isSpeaking && !readAloudController.isPaused) {
            // Preserve the logical cursor when the native queue cannot continue.
            readAloudAudioSessionLease = nil
            retireAITTSQueueForRebuild()
            if isPlaying {
                isPlaying = false
                // @Published notifies before storing. An observer may start
                // playback again during that notification.
                if !isPlaying, readAloudAudioSessionLease != nil {
                    isPlaying = true
                }
            }
            releaseReadAloudAudioSessionLease(cancelledLease)
        }
        mediaDebugPrint(
            "# READALOUD ai.delegate.didCancel",
            "remainingQueued=\(nativeSpeechPositions.count)",
            "isSpeaking=\(synthesizerIsSpeaking)"
        )
    }
}
