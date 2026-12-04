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

private struct ReaderReadAloudVoiceConfiguration: Equatable {
    let selectedIdentifier: String
    let language: String
}

private struct ReaderTTSProgressPresentation: Equatable {
    var value: Double = 0
    var upperBound: Double = 1
    var sentenceIdentifier: String?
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
    @Published public var isMediaPlayerPresented = false
    @Published public var audioURLs = [URL]()
    @Published public var isPlaying = false
    @Published public private(set) var hasStartedPlaybackForCurrentContent = false
    @Published public var isTemporarilySuspendedForLoading = false
    @Published public private(set) var isRecordedAudioSuspendedForLookup = false
    @Published public private(set) var shouldResumeRecordedAudioAfterLookupDismissal = false
    public private(set) var recordedAudioLookupOwner: ReaderMediaPlaybackOwner?
    @Published public private(set) var isAITTSSuspendedForLookup = false
    @Published public private(set) var shouldResumeAITTSAfterLookupDismissal = false
    @Published public var playbackSource: ReaderPlaybackSource = .recordedAudio
    @Published public var autoplayRequestToken: UUID?
    @Published private var ttsProgressPresentation = ReaderTTSProgressPresentation()
    public var ttsProgressValue: Double { ttsProgressPresentation.value }
    public var ttsProgressUpperBound: Double { ttsProgressPresentation.upperBound }
    public var ttsCurrentSentenceIdentifier: String? { ttsProgressPresentation.sentenceIdentifier }
    public var ttsCurrentSentenceText: String? { ttsProgressPresentation.sentenceText }
    @Published public private(set) var ttsUtteranceCount: Int = 0
    @Published public private(set) var hasPreparedAITTS = false
    @Published public private(set) var ttsQueueGeneration: Int = 0
    /// Changes for TTS transport intents and audio interruption boundaries within one queue.
    /// Async viewport alignment must not overwrite a newer transport action.
    public private(set) var ttsPlaybackInteractionRevision: UInt64 = 0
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
    private var currentContentKey: String?
    private var pendingRecordedAudioRestore: (contentKey: String, attemptID: UUID)?
    private var currentContentURL: URL?
    private var ttsUtterances = [ReaderTTSUtterance]()
    private var ttsSentenceIdentifierToIndex = [String: Int]()
    private var ttsUtteranceObjectIdentifierToIndex = [ObjectIdentifier: Int]()
    private var ttsCurrentUtteranceIndex: Int = 0
    private var ttsCurrentCharacterRange: NSRange?
    private let readAloudAudioSessionLeaseFactory: @MainActor () throws -> any ReaderReadAloudAudioSessionLease
    private var readAloudAudioSessionLease: (any ReaderReadAloudAudioSessionLease)?
    private var ttsVoiceLanguage = "ja-JP"
    private var cachedReadAloudVoiceConfiguration: ReaderReadAloudVoiceConfiguration?
    private var cachedReadAloudVoice: AVSpeechSynthesisVoice?
    private var readAloudPreparationID: UUID?
    private var nativeAITTSQueueGeneration: UInt64 = 0
    private var nextAITTSUtteranceIndexToEnqueue = 0
    private var needsReadAloudQueueRebuild = false
    private let aittsQueueWindowSize = 8
    private var shouldResumeAITTSAfterAudioInterruption = false
    private var isReadAloudAudioInterruptionActive = false
    private var didPublishCompletionForCurrentQueue = false
    private static let readAloudPositionsKey = "readerReadAloudPlaybackPositions"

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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
#endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public var hasAnyPlayableMedia: Bool {
        !audioURLs.isEmpty || hasPreparedAITTS
    }

    public var hasRecordedAudio: Bool {
        !audioURLs.isEmpty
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
        readAloudPreparationID = nil
        readAloudPreparationState = .idle
    }

    @MainActor
    public func failReadAloudPreparation(_ id: UUID, message: String) {
        guard readAloudPreparationID == id else { return }
        readAloudPreparationID = nil
        readAloudPreparationState = .failed(message)
    }

    @MainActor
    public func cancelReadAloudPreparation() {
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
    public func recordLookupRecordedAudioSuspension(
        wasPlaying: Bool,
        owner: ReaderMediaPlaybackOwner? = nil
    ) {
        // Retargeting inside the same lookup keeps its original resume intent.
        // A different media owner starts a new suspension lifetime.
        guard !isRecordedAudioSuspendedForLookup || recordedAudioLookupOwner != owner else { return }
        recordedAudioLookupOwner = owner
        isRecordedAudioSuspendedForLookup = true
        shouldResumeRecordedAudioAfterLookupDismissal = wasPlaying
    }

    @MainActor
    public func consumeOwnedLookupRecordedAudioResumeRequest()
        -> (owner: ReaderMediaPlaybackOwner, shouldResume: Bool)? {
        guard isRecordedAudioSuspendedForLookup, let owner = recordedAudioLookupOwner else { return nil }
        let shouldResume = shouldResumeRecordedAudioAfterLookupDismissal
        cancelLookupRecordedAudioSuspension()
        return (owner, shouldResume)
    }

    @MainActor
    public func consumeLookupRecordedAudioResumeRequest() -> Bool {
        // Legacy callers cannot consume a source-owned permission and resume
        // whichever unrelated recording happens to occupy the shared player.
        let shouldResume = recordedAudioLookupOwner == nil
            && isRecordedAudioSuspendedForLookup && shouldResumeRecordedAudioAfterLookupDismissal
        cancelLookupRecordedAudioSuspension()
        return shouldResume
    }

    @MainActor
    public func cancelLookupRecordedAudioSuspension() {
        isRecordedAudioSuspendedForLookup = false
        shouldResumeRecordedAudioAfterLookupDismissal = false
        recordedAudioLookupOwner = nil
    }

    @MainActor
    public func recordLookupAITTSSuspension(wasPlaying: Bool) {
        guard !isAITTSSuspendedForLookup else { return }
        isAITTSSuspendedForLookup = true
        // Opening a lookup after an interruption sees paused speech. Preserve
        // the earlier intent before the lookup's normal seek retires it.
        shouldResumeAITTSAfterLookupDismissal = wasPlaying
            || (isReadAloudAudioInterruptionActive && shouldResumeAITTSAfterAudioInterruption)
    }

    @MainActor
    public func consumeLookupAITTSResumeRequest() -> Bool {
        let shouldResume = isAITTSSuspendedForLookup && shouldResumeAITTSAfterLookupDismissal
        isAITTSSuspendedForLookup = false
        shouldResumeAITTSAfterLookupDismissal = false
        guard isReadAloudAudioInterruptionActive else { return shouldResume }
        // Dismissal consumes the lookup's one-shot permission, but the audio
        // session still belongs to the interruption until an allowed end.
        if shouldResume { shouldResumeAITTSAfterAudioInterruption = true }
        return false
    }

    @MainActor
    public func cancelLookupAITTSSuspension() {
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
                || currentRecordedMediaURL != nil
                || hasRecordedAudio
                || !contentVoiceAudioURLs.isEmpty
        case .aiTextToSpeech:
            return hasPreparedAITTS
        }
    }

    /// Primes controls from the local restore record without requesting autoplay.
    @MainActor
    @discardableResult
    public func prepareInitialRestoreRecordedAudio(
        contentKey: String,
        contentURL: URL,
        audioURLs: [URL],
        pendingCommitFor attemptID: UUID? = nil
    ) -> Bool {
        guard !audioURLs.isEmpty,
              currentContentKey == nil || currentContentKey == contentKey,
              !isMediaPlayerPresented || playbackSource == .recordedAudio else {
            return false
        }
        if currentContentKey != contentKey {
            currentContentKey = contentKey
            resetPlaybackStateForIncomingContent()
        }
        currentContentURL = contentURL
        if self.audioURLs != audioURLs { self.audioURLs = audioURLs }
        if !isMediaPlayerPresented {
            transitionToRecordedAudioPresentation(reason: "initialReaderRestore")
        }
        pendingRecordedAudioRestore = attemptID.map { (contentKey, $0) }
        return true
    }

    @MainActor
    public func withdrawPendingRecordedAudioRestore(attemptID: UUID) {
        guard let pendingRecordedAudioRestore, pendingRecordedAudioRestore.attemptID == attemptID else { return }
        self.pendingRecordedAudioRestore = nil
        guard pendingRecordedAudioRestore.contentKey == currentContentKey,
              playbackSource == .recordedAudio, !isPlaying else { return }
        currentContentKey = nil
        currentContentURL = nil
        closePlaybackPresentation()
        audioURLs = []
    }

    @MainActor
    public func onNavigationCommitted(content: any ReaderContentProtocol, newState: WebViewState) async throws {
        let incomingContentKey = content.compoundKey
        let restoresCurrentAudio = pendingRecordedAudioRestore?.contentKey == incomingContentKey
            && currentContentKey == incomingContentKey
            && currentContentURL?.matchesReaderURL(content.url) == true
        pendingRecordedAudioRestore = nil
        if currentContentKey != incomingContentKey {
            currentContentKey = incomingContentKey
            resetPlaybackStateForIncomingContent()
        }
        currentContentURL = content.url
        let voiceAudioURLs = content.resolvedVoiceAudioURLs
        if restoresCurrentAudio {
            // The committed wrapper can temporarily lack audio metadata.
            // Preserve both the admitted queue and any open/close choice.
            if !voiceAudioURLs.isEmpty && voiceAudioURLs != audioURLs {
                audioURLs = voiceAudioURLs
            }
            return
        }
        if !newState.pageURL.isNativeReaderView, newState.pageURL.host != nil, !newState.pageURL.isFileURL {
            if voiceAudioURLs != audioURLs {
                audioURLs = voiceAudioURLs
            }
            if !voiceAudioURLs.isEmpty && content.autoOpenMediaPlayer {
#if DEBUG
                if !isMediaPlayerPresented {
                }
#endif
                isMediaPlayerPresented = true
            } else if playbackSource == .recordedAudio, isMediaPlayerPresented {
                cancelAutoplayRequest(reason: "navigation.noRecordedAudio")
                isMediaPlayerPresented = false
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
    }

    @MainActor
    public func requestAutoplay() {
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
        isPlaying = false
        isMediaPlayerPresented = false
    }

    @MainActor
    public func pauseReadAloudForBackgroundIfNeeded() {
        revokeReadAloudResumeIntent()
        guard playbackSource == .aiTextToSpeech else { return }
        if isPlaying || readAloudController.isSpeaking {
            pauseAITTS()
        }
        isPlaying = false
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
        restoreReadAloudPositionIfAvailable()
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
            playAITTS()
        }
    }

    @MainActor
    public func playAITTS() {
        recordAITTSPlaybackInteraction()
        playAITTSPlayback()
    }

    private func playAITTSPlayback() {
        guard !isReadAloudAudioInterruptionActive else {
            mediaDebugPrint("# READALOUD ai.play.skip", "reason=audioInterruptionActive")
            return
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
        // An explicit replay supersedes a pending next-section preparation.
        // A prepared result also retires its own request at this playback
        // handoff; cancellation after that handoff cannot undo the new queue.
        cancelReadAloudPreparation()
        if readAloudController.isPaused && !needsReadAloudQueueRebuild {
            guard activateReadAloudAudioSession(), let authority = readAloudPlaybackAuthority else {
                isPlaying = false
                return
            }
            let didContinue = readAloudController.continueSpeaking()
            guard ownsReadAloudPlayback(authority) else { return }
            guard didContinue else {
                deactivateReadAloudAudioSession()
                mediaDebugPrint("# READALOUD ai.play.resumeFailed")
                return
            }
            if shouldEnqueueSpeechSynthesizerUtterances {
                fillAITTSQueueWindow(authority: authority)
            }
            guard ownsReadAloudPlayback(authority) else { return }
            isPlaying = true
            guard ownsReadAloudPlayback(authority) else { return }
            registerPlaybackStart(contentKey: currentContentKey)
            mediaDebugPrint("# READALOUD ai.play.resumed")
            return
        }
        let upperBound = max(ttsProgressUpperBound, 1)
        if ttsProgressValue >= (upperBound - 0.0001) {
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
        recordAITTSPlaybackInteraction()
        revokeReadAloudResumeIntent()
        // Explicit Pause also retires text collection and section continuation.
        if isPreparingReadAloud { cancelReadAloudPreparation() }
        pauseAITTSPlayback()
    }

    private func revokeReadAloudResumeIntent() {
        shouldResumeAITTSAfterAudioInterruption = false
        cancelLookupAITTSSuspension()
    }

    private func pauseAITTSPlayback() {
        // Keep the physical session through the native call, but withdraw its
        // callback authority before a synchronous finish can acknowledge speech.
        let lease = readAloudAudioSessionLease
        readAloudAudioSessionLease = nil
        defer { releaseReadAloudAudioSessionLease(lease) }

        let queue = nativeAITTSQueueGeneration
        let revision = ttsPlaybackInteractionRevision
        isPlaying = false
        guard nativeAITTSQueueGeneration == queue, ttsPlaybackInteractionRevision == revision,
              readAloudAudioSessionLease == nil else { return }
        persistReadAloudPosition()
        guard nativeAITTSQueueGeneration == queue, ttsPlaybackInteractionRevision == revision,
              readAloudAudioSessionLease == nil else { return }
        let nativePaused = readAloudController.isPaused
            || (readAloudController.isSpeaking && readAloudController.pauseSpeaking(at: .immediate))
        guard nativeAITTSQueueGeneration == queue, ttsPlaybackInteractionRevision == revision,
              readAloudAudioSessionLease == nil else { return }
        if !nativePaused && (!ttsUtteranceObjectIdentifierToIndex.isEmpty || needsReadAloudQueueRebuild) {
            stopAITTSSynthesizerForQueueSwap()
            if nativeAITTSQueueGeneration == (queue &+ 1), ttsPlaybackInteractionRevision == revision,
               readAloudAudioSessionLease == nil {
                needsReadAloudQueueRebuild = true
            }
        }
        mediaDebugPrint("# READALOUD ai.pause")
    }

    @MainActor
    public func stopAITTSIfNeeded() {
        recordAITTSPlaybackInteraction()
        stopAITTSPlayback(clearQueue: false)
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
        seekAITTS(toUtteranceIndex: boundedIndex, shouldPlay: shouldPlay)
    }

    @MainActor
    public func seekAITTS(toSentenceIdentifier sentenceIdentifier: String, shouldPlay: Bool) {
        guard let index = ttsSentenceIdentifierToIndex[sentenceIdentifier] else { return }
        seekAITTS(toUtteranceIndex: index, shouldPlay: shouldPlay)
    }

    @MainActor
    public func registerPlaybackStart(contentKey: String?) {
        guard let key = contentKey else { return }
        if currentContentKey != key {
            currentContentKey = key
        }
        if !hasStartedPlaybackForCurrentContent {
            hasStartedPlaybackForCurrentContent = true
        }
    }

    @MainActor
    private func seekAITTS(toUtteranceIndex index: Int, shouldPlay: Bool) {
        guard !ttsUtterances.isEmpty else { return }
        recordAITTSPlaybackInteraction()
        let boundedIndex = min(max(index, 0), ttsUtterances.count - 1)
        retireReadAloudContinuationForSeek()
        ttsCurrentUtteranceIndex = boundedIndex
        ttsCurrentCharacterRange = nil
        updateAITTSProgress()
        persistReadAloudPosition()

        stopAITTSSynthesizerForQueueSwap()

        if shouldPlay {
            beginSpeakingFromCurrentUtterance()
        } else {
            deactivateReadAloudAudioSession()
            isPlaying = false
        }
    }

    @MainActor
    private func seekAITTSToEnd() {
        guard !ttsUtterances.isEmpty else { return }
        recordAITTSPlaybackInteraction()
        let lastIndex = ttsUtterances.count - 1
        retireReadAloudContinuationForSeek()
        ttsCurrentUtteranceIndex = lastIndex
        let utterance = ttsUtterances[lastIndex]
        ttsCurrentCharacterRange = NSRange(location: utterance.text.utf16.count, length: 0)
        stopAITTSSynthesizerForQueueSwap()
        deactivateReadAloudAudioSession()
        isPlaying = false
        updateAITTSProgress(forceEndOfUtterance: true)
        clearPersistedReadAloudPosition()
    }

    private func recordAITTSPlaybackInteraction() {
        ttsPlaybackInteractionRevision &+= 1
    }

    private func retireReadAloudContinuationForSeek() {
        shouldResumeAITTSAfterAudioInterruption = false
        // Withdraw both a dispatched continuation and a deferred completion.
        cancelReadAloudPreparation()
        ttsPlaybackCompletedQueueGeneration = nil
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
        ttsCurrentCharacterRange = nil
        stopAITTSSynthesizerForQueueSwap()
        guard activateReadAloudAudioSession(), let authority = readAloudPlaybackAuthority else {
            needsReadAloudQueueRebuild = readAloudController.isPaused
            isPlaying = false
            return
        }

        guard shouldEnqueueSpeechSynthesizerUtterances else {
            isPlaying = true
            registerPlaybackStart(contentKey: currentContentKey)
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

        nextAITTSUtteranceIndexToEnqueue = startIndex
        let voice = configuredReadAloudVoice()
        guard ownsReadAloudPlayback(authority) else { return }
        let hasMissingVoice = voice == nil
        fillAITTSQueueWindow(authority: authority, voice: voice)

        guard ownsReadAloudPlayback(authority) else { return }
        isPlaying = true
        guard ownsReadAloudPlayback(authority) else { return }
        registerPlaybackStart(contentKey: currentContentKey)
        updateAITTSProgress()
        guard ownsReadAloudPlayback(authority) else { return }
        persistReadAloudPosition()
        mediaDebugPrint(
            "# READALOUD ai.speak.queued",
            "startIndex=\(startIndex)",
            "queuedCount=\(ttsUtteranceObjectIdentifierToIndex.count)",
            "language=\(ttsVoiceLanguage)",
            "missingPreferredVoice=\(hasMissingVoice)",
            "synthesizerQueueingEnabled=true"
        )
    }

    @MainActor
    private func stopAITTSPlayback(clearQueue: Bool, resetCurrentSentenceProgress: Bool = true) {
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
        } else if resetCurrentSentenceProgress {
            ttsCurrentCharacterRange = nil
            updateAITTSProgress()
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
        let absoluteProgress = min(Double(boundedIndex) + locationFraction, upperBound)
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
        let presentation = ReaderTTSProgressPresentation(
            value: value,
            upperBound: upperBound,
            sentenceIdentifier: sentenceIdentifier,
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
        guard let storageKey = readAloudPositionStorageKey, hasPreparedAITTS else { return }
        var positions = UserDefaults.standard.dictionary(forKey: Self.readAloudPositionsKey) ?? [:]
        positions[storageKey] = ttsProgressValue
        UserDefaults.standard.set(positions, forKey: Self.readAloudPositionsKey)
    }

    private func restoreReadAloudPositionIfAvailable() {
        guard let storageKey = readAloudPositionStorageKey,
              let number = UserDefaults.standard.dictionary(forKey: Self.readAloudPositionsKey)?[storageKey] as? NSNumber,
              !ttsUtterances.isEmpty
        else { return }
        let index = min(max(Int(floor(number.doubleValue)), 0), ttsUtterances.count - 1)
        ttsCurrentUtteranceIndex = index
        ttsCurrentCharacterRange = nil
        updateAITTSProgress()
    }

    private func clearPersistedReadAloudPosition() {
        guard let storageKey = readAloudPositionStorageKey else { return }
        var positions = UserDefaults.standard.dictionary(forKey: Self.readAloudPositionsKey) ?? [:]
        positions.removeValue(forKey: storageKey)
        UserDefaults.standard.set(positions, forKey: Self.readAloudPositionsKey)
    }

    @MainActor
    private func stopAITTSSynthesizerForQueueSwap() {
        // Retire obsolete callbacks before native stop can deliver them synchronously.
        nativeAITTSQueueGeneration &+= 1
        ttsUtteranceObjectIdentifierToIndex.removeAll(keepingCapacity: true)
        nextAITTSUtteranceIndexToEnqueue = 0
        needsReadAloudQueueRebuild = false
        _ = readAloudController.stopSpeaking(at: .immediate)
    }

    private func retireAITTSQueueForRebuild() {
        ttsUtteranceObjectIdentifierToIndex.removeAll(keepingCapacity: true)
        needsReadAloudQueueRebuild = true
    }

    private struct ReadAloudPlaybackAuthority {
        let lease: any ReaderReadAloudAudioSessionLease
        let queue: UInt64
        let revision: UInt64
    }

    private var readAloudPlaybackAuthority: ReadAloudPlaybackAuthority? {
        guard !isReadAloudAudioInterruptionActive, let lease = readAloudAudioSessionLease else { return nil }
        return ReadAloudPlaybackAuthority(lease: lease, queue: nativeAITTSQueueGeneration,
                                           revision: ttsPlaybackInteractionRevision)
    }

    private func isCurrentReadAloudTransport(_ authority: ReadAloudPlaybackAuthority) -> Bool {
        nativeAITTSQueueGeneration == authority.queue && ttsPlaybackInteractionRevision == authority.revision
    }

    private func ownsReadAloudPlayback(_ authority: ReadAloudPlaybackAuthority) -> Bool {
        !isReadAloudAudioInterruptionActive && readAloudAudioSessionLease === authority.lease
            && isCurrentReadAloudTransport(authority)
    }

    private func fillAITTSQueueWindow(authority: ReadAloudPlaybackAuthority, voice: AVSpeechSynthesisVoice? = nil) {
        guard ownsReadAloudPlayback(authority) else { return }
        let voice = voice ?? configuredReadAloudVoice()
        // Native speak may reenter a playback callback or a transport command.
        while ownsReadAloudPlayback(authority),
              ttsUtteranceObjectIdentifierToIndex.count < aittsQueueWindowSize,
              nextAITTSUtteranceIndexToEnqueue < ttsUtterances.count {
            let index = nextAITTSUtteranceIndexToEnqueue
            nextAITTSUtteranceIndexToEnqueue += 1
            let item = ttsUtterances[index]
            let speechUtterance = AVSpeechUtterance(string: item.text)
            speechUtterance.voice = voice
            speechUtterance.rate = configuredReadAloudRate()
            ttsUtteranceObjectIdentifierToIndex[ObjectIdentifier(speechUtterance)] = index
            readAloudController.speak(speechUtterance)
        }
    }

    private func configuredReadAloudVoice() -> AVSpeechSynthesisVoice? {
        let selectedIdentifier = UserDefaults.standard.string(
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
        let defaults = UserDefaults.standard
        let storedRate = defaults.object(forKey: ReaderReadAloudSettings.rateKey) == nil
            ? ReaderReadAloudSettings.defaultRate
            : defaults.double(forKey: ReaderReadAloudSettings.rateKey)
        return Float(min(
            max(storedRate, ReaderReadAloudSettings.supportedRateRange.lowerBound),
            ReaderReadAloudSettings.supportedRateRange.upperBound
        ))
    }

    private func activateReadAloudAudioSession() -> Bool {
        // Playing seeks reach this path without going through playAITTS().
        guard !isReadAloudAudioInterruptionActive else { return false }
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
        let wasAlreadyInterrupted = isReadAloudAudioInterruptionActive
        // Close playback admission before observable preparation cancellation
        // can call back into Play, including before the source switches to TTS.
        isReadAloudAudioInterruptionActive = true
        if !wasAlreadyInterrupted, playbackSource == .aiTextToSpeech {
            recordAITTSPlaybackInteraction()
        }
        // Retire pending preparation before it can install and autoplay a queue.
        if isPreparingReadAloud { cancelReadAloudPreparation() }
        guard !wasAlreadyInterrupted, isReadAloudAudioInterruptionActive else { return }
        guard playbackSource == .aiTextToSpeech else { return }
        shouldResumeAITTSAfterAudioInterruption = isPlaying
        pauseAITTSPlayback()
        isPlaying = false
    }

    func endReadAloudAudioInterruption(permitsResume: Bool) {
        guard isReadAloudAudioInterruptionActive else { return }
        isReadAloudAudioInterruptionActive = false
        if playbackSource == .aiTextToSpeech { recordAITTSPlaybackInteraction() }
        guard permitsResume else {
            shouldResumeAITTSAfterAudioInterruption = false
            // A later lookup dismissal cannot revive denied resume permission.
            cancelLookupAITTSSuspension()
            return
        }
        let shouldResume = shouldResumeAITTSAfterAudioInterruption
            && playbackSource == .aiTextToSpeech && isMediaPlayerPresented && hasPreparedAITTS
        shouldResumeAITTSAfterAudioInterruption = false
        guard shouldResume else { return }
        if isAITTSSuspendedForLookup {
            shouldResumeAITTSAfterLookupDismissal = true
            return
        }
        // Resuming is part of this boundary, not a second transport intent.
        playAITTSPlayback()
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

    func pauseReadAloudForDisconnectedRoute() {
        // Initial speech preparation can still be collecting text while the
        // playback source is recorded audio. Retire only active preparation.
        if isPreparingReadAloud {
            cancelReadAloudPreparation()
        }
        guard playbackSource == .aiTextToSpeech else { return }
        cancelLookupAITTSSuspension()
        // A pending completion must not advance the chapter after route loss.
        ttsPlaybackCompletedQueueGeneration = nil
        stopAITTSPlayback(clearQueue: false, resetCurrentSentenceProgress: false)
    }

    @MainActor
    private func resetPlaybackStateForIncomingContent() {
        hasStartedPlaybackForCurrentContent = false
        isTemporarilySuspendedForLoading = false
        playbackFailure = nil
        playbackSource = .recordedAudio
        autoplayRequestToken = nil
        cancelReadAloudPreparation()
        stopAITTSPlayback(clearQueue: true)
    }
}

@MainActor
extension ReaderMediaPlayerViewModel: @preconcurrency AVSpeechSynthesizerDelegate {
    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard let index = ttsUtteranceObjectIdentifierToIndex[ObjectIdentifier(utterance)],
              readAloudAudioSessionLease != nil else { return }
        ttsCurrentUtteranceIndex = index
        ttsCurrentCharacterRange = nil
        if !isPlaying {
            isPlaying = true
        }
        registerPlaybackStart(contentKey: currentContentKey)
        updateAITTSProgress()
        persistReadAloudPosition()
        mediaDebugPrint(
            "# READALOUD ai.delegate.didStart",
            "index=\(index)",
            "textLength=\(utterance.speechString.count)"
        )
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        guard let index = ttsUtteranceObjectIdentifierToIndex[ObjectIdentifier(utterance)],
              readAloudAudioSessionLease != nil else { return }
        ttsCurrentUtteranceIndex = index
        ttsCurrentCharacterRange = characterRange
        if !isPlaying {
            isPlaying = true
        }
        registerPlaybackStart(contentKey: currentContentKey)
        updateAITTSProgress()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        guard ttsUtteranceObjectIdentifierToIndex[ObjectIdentifier(utterance)] != nil else { return }
        isPlaying = false
        mediaDebugPrint("# READALOUD ai.delegate.didPause")
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        guard ttsUtteranceObjectIdentifierToIndex[ObjectIdentifier(utterance)] != nil,
              readAloudAudioSessionLease != nil else { return }
        isPlaying = true
        registerPlaybackStart(contentKey: currentContentKey)
        mediaDebugPrint("# READALOUD ai.delegate.didContinue")
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        guard let index = ttsUtteranceObjectIdentifierToIndex[key] else { return }
        guard let authority = readAloudPlaybackAuthority else {
            // Native consumed an utterance while playback was unleased. Keep
            // the logical cursor and rebuild its native queue on the next Play.
            retireAITTSQueueForRebuild()
            return
        }
        ttsUtteranceObjectIdentifierToIndex.removeValue(forKey: key)
        if index >= (ttsUtterances.count - 1) {
            shouldResumeAITTSAfterAudioInterruption = false
            ttsCurrentUtteranceIndex = max(ttsUtterances.count - 1, 0)
            ttsCurrentCharacterRange = NSRange(location: utterance.speechString.utf16.count, length: 0)
            updateAITTSProgress(forceEndOfUtterance: true)
            guard ownsReadAloudPlayback(authority) else { return }
            isPlaying = false
            guard ownsReadAloudPlayback(authority) else { return }
            deactivateReadAloudAudioSession()
            guard isCurrentReadAloudTransport(authority), readAloudAudioSessionLease == nil else { return }
            if !didPublishCompletionForCurrentQueue {
                clearPersistedReadAloudPosition()
                didPublishCompletionForCurrentQueue = true
                ttsPlaybackCompletedQueueGeneration = ttsQueueGeneration
                guard isCurrentReadAloudTransport(authority) else { return }
                ttsPlaybackCompletionGeneration &+= 1
            }
        } else {
            fillAITTSQueueWindow(authority: authority)
            guard ownsReadAloudPlayback(authority) else {
                if nativeAITTSQueueGeneration == authority.queue, readAloudAudioSessionLease == nil {
                    retireAITTSQueueForRebuild()
                }
                return
            }
            ttsCurrentUtteranceIndex = index + 1
            ttsCurrentCharacterRange = nil
            updateAITTSProgress()
            guard ownsReadAloudPlayback(authority) else { return }
            persistReadAloudPosition()
        }
        mediaDebugPrint(
            "# READALOUD ai.delegate.didFinish",
            "index=\(index)",
            "remainingQueued=\(ttsUtteranceObjectIdentifierToIndex.count)",
            "isSpeaking=\(synthesizer.isSpeaking)"
        )
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        guard ttsUtteranceObjectIdentifierToIndex[key] != nil else {
            return
        }
        ttsUtteranceObjectIdentifierToIndex.removeValue(forKey: key)
        if !synthesizer.isSpeaking && !synthesizer.isPaused {
            isPlaying = false
        }
        mediaDebugPrint(
            "# READALOUD ai.delegate.didCancel",
            "remainingQueued=\(ttsUtteranceObjectIdentifierToIndex.count)",
            "isSpeaking=\(synthesizer.isSpeaking)"
        )
    }
}

