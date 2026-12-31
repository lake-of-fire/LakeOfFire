import XCTest
import AVFoundation
@testable import SwiftUIWebView
@testable import LakeOfFireCore
import Combine
import RealmSwift
import RealmSwiftGaps
@testable import LakeOfFireContent
@testable import LakeOfFireReader

@MainActor
private final class FakeReaderSpeechSynthesizer: ReaderSpeechSynthesizing {
    var delegate: (any AVSpeechSynthesizerDelegate)?
    var isSpeaking = false
    var isPaused = false
    private(set) var spokenTexts = [String]()
    private(set) var spokenUtterances = [AVSpeechUtterance]()

    func speak(_ utterance: AVSpeechUtterance) {
        spokenTexts.append(utterance.speechString)
        spokenUtterances.append(utterance)
        isSpeaking = true
        isPaused = false
    }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        let wasActive = isSpeaking || isPaused
        isSpeaking = false
        isPaused = false
        return wasActive
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        guard isSpeaking else { return false }
        isSpeaking = false
        isPaused = true
        return true
    }

    func continueSpeaking() -> Bool {
        guard isPaused else { return false }
        isPaused = false
        isSpeaking = true
        return true
    }
}

final class ReaderMediaMetadataTests: XCTestCase {

    @MainActor
    func testSameArticleCommitPreservesRecordedPresentationAndTransientAudioMetadata() async throws {
        for remainsOpen in [false, true] {
            let model = ReaderMediaPlayerViewModel()
            let content = HistoryRecord()
            content.url = URL(string: "https://example.com/recorded-session")!
            content.updateCompoundKey()
            let audio = URL(string: "https://example.com/recorded-session.m4a")!
            content.voiceAudioURL = audio
            content.autoOpenMediaPlayer = true
            var state = WebViewState.empty
            state.pageURL = content.url
            try await model.onNavigationCommitted(content: content, newState: state)
            let load = model.currentContentLoadID
            model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: load)
            if !remainsOpen { model.closePlaybackPresentation() }
            model.isPlaying = false
            // Opposite auto-open metadata must not override the user's current
            // choice during either a synthetic commit or automatic refresh.
            content.autoOpenMediaPlayer = !remainsOpen
            try await model.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)
            XCTAssertEqual(model.isMediaPlayerPresented, remainsOpen)
            XCTAssertEqual(model.shouldShowMinimizedPlaybackControls, remainsOpen)
            XCTAssertEqual(model.playbackSource, .recordedAudio)
            XCTAssertFalse(model.isPlaying)
            content.voiceAudioURL = nil
            state.pageURL = URL(string: "about:blank")!
            try await model.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)
            XCTAssertEqual(model.audioURLs, [audio])
            XCTAssertEqual(model.currentContentLoadID, load)
            XCTAssertTrue(model.hasStartedPlaybackForCurrentContent)
            XCTAssertEqual(model.isMediaPlayerPresented, remainsOpen)
            XCTAssertEqual(model.playbackSource, .recordedAudio)
            model.closePlaybackPresentation()
        }
    }

    @MainActor
    func testUnsupportedSameDocumentReplacementRetiresRecordedPlayback() async throws {
        let model = ReaderMediaPlayerViewModel()
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/article")!
        content.updateCompoundKey()
        content.voiceAudioURL = URL(string: "https://example.com/voice.m4a")!
        content.autoOpenMediaPlayer = true
        var state = WebViewState.empty
        state.pageURL = content.url
        try await model.onNavigationCommitted(content: content, newState: state)
        let loadID = model.currentContentLoadID
        XCTAssertTrue(model.isMediaPlayerPresented)
        model.isPlaying = true
        model.requestAutoplay()
        model.recordLookupRecordedAudioSuspension(wasPlaying: true)

        let unsupported = URL(string: "https://example.com/voice.OGG?lang=ja")!
        content.voiceAudioURL = unsupported
        content.voiceAudioURLs.append(URL(string: "https://example.com/alternative.oga")!)
        try await model.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)

        XCTAssertEqual(model.currentContentLoadID, loadID)
        XCTAssertEqual(content.resolvedVoiceAudioURLs.first, unsupported)
        XCTAssertTrue(model.audioURLs.isEmpty)
        XCTAssertFalse(model.hasRecordedAudio)
        XCTAssertFalse(model.isMediaPlayerPresented)
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.autoplayRequestToken)
        XCTAssertFalse(model.consumeLookupRecordedAudioResumeRequest())
    }

    @MainActor
    func testFirstRestoreCommitRetainsMissingMetadataAndRetiresUnsupportedReplacement() async throws {
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/restored")!
        content.updateCompoundKey()
        let playable = URL(string: "https://example.com/voice.m4a")!
        let unsupported = URL(string: "https://example.com/voice.oga")!
        var state = WebViewState.empty
        state.pageURL = content.url

        for committedAudioURL in [nil, unsupported] {
            let model = ReaderMediaPlayerViewModel()
            let navigator = WebViewNavigator()
            let intent = navigator.beginNavigationIntent()
            guard case .issued(let receipt) = navigator.dispatch(URLRequest(url: content.url), for: intent) else {
                return XCTFail("The restore navigation must be accepted")
            }
            model.requestRecordedAudioRestore(attempt: UUID(), url: content.url, request: receipt)
            model.beginCommittedPlaybackLoad(at: content.url, navigator: navigator)
            let loadID = model.currentContentLoadID

            content.voiceAudioURL = committedAudioURL
            try await model.onNavigationCommitted(content: content, newState: state)
            XCTAssertEqual(model.currentContentLoadID, loadID)
            XCTAssertFalse(model.isMediaPlayerPresented)
            XCTAssertTrue(model.audioURLs.isEmpty)

            content.voiceAudioURL = playable
            try await model.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)
            XCTAssertEqual(model.currentContentLoadID, loadID)
            XCTAssertEqual(model.isMediaPlayerPresented, committedAudioURL == nil)
            XCTAssertEqual(model.audioURLs, [playable])

            content.voiceAudioURL = unsupported
            try await model.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)
            XCTAssertEqual(model.currentContentLoadID, loadID)
            XCTAssertFalse(model.isMediaPlayerPresented)
            XCTAssertTrue(model.audioURLs.isEmpty)
        }
    }

    @MainActor
    func testSameDocumentURLChangeKeepsPlaybackUseButReloadDoesNot() async throws {
        let model = ReaderMediaPlayerViewModel()
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/audio-anchor")!
        content.updateCompoundKey()
        try await model.onNavigationCommitted(content: content, newState: .empty)
        let load = model.currentContentLoadID
        model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: load)
        try await model.onNavigationCommitted(content: content, newState: .empty, startsNewDocument: false)
        XCTAssertEqual(model.currentContentLoadID, load)
        XCTAssertTrue(model.hasStartedPlaybackForCurrentContent)
        try await model.onNavigationCommitted(content: content, newState: .empty)
        XCTAssertNotEqual(model.currentContentLoadID, load)
        XCTAssertFalse(model.hasStartedPlaybackForCurrentContent)
    }


    @MainActor
    func testMinimizedControlsRequireFirstPlaybackForCurrentDocument() async throws {
        let model = ReaderMediaPlayerViewModel()
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/audio-current")!
        content.compoundKey = "current"
        content.voiceAudioURL = URL(string: "https://example.com/audio.m4a")!
        content.autoOpenMediaPlayer = true
        var state = WebViewState.empty
        state.pageURL = content.url
        try await model.onNavigationCommitted(content: content, newState: state)
        XCTAssertTrue(model.hasAnyPlayableMedia)
        XCTAssertFalse(model.shouldShowMinimizedPlaybackControls)
        model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: model.currentContentLoadID)
        XCTAssertTrue(model.shouldShowMinimizedPlaybackControls)
        model.isPlaying = false
        XCTAssertTrue(model.shouldShowMinimizedPlaybackControls, "Pause retains current-document first use")
        let nextLaunch = ReaderMediaPlayerViewModel()
        XCTAssertFalse(nextLaunch.shouldShowMinimizedPlaybackControls)
    }

    @MainActor
    func testSameURLReloadWithdrawsPlaybackAndRejectsPriorLoadCallback() async throws {
        let model = ReaderMediaPlayerViewModel()
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/reloaded-audio")!
        content.updateCompoundKey()
        try await model.onNavigationCommitted(content: content, newState: .empty)
        let previous = model.currentContentLoadID
        model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: previous)
        XCTAssertTrue(model.hasStartedPlaybackForCurrentContent)
        try await model.onNavigationCommitted(content: content, newState: .empty)
        XCTAssertNotEqual(model.currentContentLoadID, previous)
        XCTAssertFalse(model.hasStartedPlaybackForCurrentContent)
        model.isMediaPlayerPresented = true
        model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: previous)
        XCTAssertFalse(model.shouldShowMinimizedPlaybackControls)
        model.registerPlaybackStart(contentKey: content.compoundKey, contentLoadID: model.currentContentLoadID)
        XCTAssertTrue(model.shouldShowMinimizedPlaybackControls)
    }

    @MainActor
    func testStalePlaybackCannotRetargetReplacementOrPendingDocument() async throws {
        let model = ReaderMediaPlayerViewModel()
        let url = URL(string: "https://example.com/audio")!
        var state = WebViewState.empty
        state.pageURL = url
        let original = HistoryRecord()
        original.url = url
        original.compoundKey = "old"
        try await model.onNavigationCommitted(content: original, newState: state)
        let old = model.currentContentLoadID
        model.invalidatePlaybackForDocumentLoad()
        model.registerPlaybackStart(contentKey: "old", contentLoadID: old)
        XCTAssertFalse(model.hasStartedPlaybackForCurrentContent)
        let replacement = HistoryRecord()
        replacement.url = url
        replacement.compoundKey = "new"
        try await model.onNavigationCommitted(content: replacement, newState: state)
        let current = model.currentContentLoadID
        model.registerPlaybackStart(contentKey: "old", contentLoadID: current)
        model.registerPlaybackStart(contentKey: "old", contentLoadID: old)
        XCTAssertFalse(model.hasStartedPlaybackForCurrentContent)
        XCTAssertTrue(model.isCurrentPlaybackContent(contentKey: "new", contentLoadID: current))
        model.registerPlaybackStart(contentKey: "new", contentLoadID: current)
        XCTAssertTrue(model.hasStartedPlaybackForCurrentContent)
    }

    func testAudioAvailabilitySnapshotKeepsRecordedAndReadAloudIndependent() {
        let ebookURL = URL(string: "ebook://book/section.epub")!
        let ebook = ReaderAudioAvailabilitySnapshot(
            contentURL: ebookURL,
            pageURL: ebookURL,
            isReaderModeContent: false,
            recordedAudioURLs: []
        )
        XCTAssertFalse(ebook.hasRecordedAudio)
        XCTAssertTrue(ebook.canReadAloud)
        XCTAssertTrue(ebook.hasAnyPlayableAudio)

        let articleURL = URL(string: "https://example.com/article")!
        let recordedArticle = ReaderAudioAvailabilitySnapshot(
            contentURL: articleURL,
            pageURL: articleURL,
            isReaderModeContent: false,
            recordedAudioURLs: [URL(string: "https://example.com/audio.m4a")!]
        )
        XCTAssertTrue(recordedArticle.hasRecordedAudio)
        XCTAssertFalse(recordedArticle.canReadAloud)
        XCTAssertTrue(recordedArticle.hasAnyPlayableAudio)
    }

    @MainActor
    func testInjectedSpeechControllerMakesReadAloudPlaybackDeterministic() {
        let synthesizer = FakeReaderSpeechSynthesizer()
        let controller = ReaderReadAloudController(synthesizer: synthesizer)
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: controller,
            readAloudVoiceResolver: { _, _ in nil }
        )

        XCTAssertTrue(viewModel.presentAITTS(
            utterances: [
                ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One."),
                ReaderTTSUtterance(sentenceIdentifier: "s2", text: "Two."),
            ],
            preferredLanguage: "en-US",
            autoplay: true
        ))
        XCTAssertEqual(synthesizer.spokenTexts, ["One.", "Two."])
        XCTAssertTrue(viewModel.isPlaying)

        viewModel.pauseAITTS()
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertFalse(viewModel.isPlaying)

        viewModel.playAITTS()
        XCTAssertTrue(synthesizer.isSpeaking)
        XCTAssertTrue(viewModel.isPlaying)
    }

    @MainActor
    func testSpeechProgressPublishesOneCoherentChangeAndSkipsIdenticalCallbacks() throws {
        let synthesizer = FakeReaderSpeechSynthesizer()
        let controller = ReaderReadAloudController(synthesizer: synthesizer)
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: controller,
            readAloudVoiceResolver: { _, _ in nil }
        )

        XCTAssertTrue(viewModel.presentAITTS(
            utterances: [ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One.")],
            preferredLanguage: "en-US",
            autoplay: true
        ))
        let utterance = try XCTUnwrap(synthesizer.spokenUtterances.first)
        var publicationCount = 0
        let cancellable = viewModel.objectWillChange.sink {
            publicationCount += 1
        }

        let spokenRange = NSRange(location: 0, length: 2)
        viewModel.speechSynthesizer(
            AVSpeechSynthesizer(),
            willSpeakRangeOfSpeechString: spokenRange,
            utterance: utterance
        )

        XCTAssertEqual(publicationCount, 1)
        XCTAssertEqual(viewModel.ttsProgressValue, 0.5)
        XCTAssertEqual(viewModel.ttsProgressUpperBound, 1)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "s1")
        XCTAssertEqual(viewModel.ttsCurrentSentenceText, "One.")

        viewModel.speechSynthesizer(
            AVSpeechSynthesizer(),
            willSpeakRangeOfSpeechString: spokenRange,
            utterance: utterance
        )
        XCTAssertEqual(publicationCount, 1)
        withExtendedLifetime(cancellable) {}
    }

    @MainActor
    func testReadAloudVoiceResolutionIsReusedAcrossLookupStyleQueueResumes() async {
        let synthesizer = FakeReaderSpeechSynthesizer()
        let controller = ReaderReadAloudController(synthesizer: synthesizer)
        var resolutionCount = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: controller,
            readAloudVoiceResolver: { _, _ in
                resolutionCount += 1
                return nil
            }
        )
        let utterances = (1...10).map {
            ReaderTTSUtterance(sentenceIdentifier: "s\($0)", text: "Sentence \($0).")
        }

        XCTAssertTrue(viewModel.presentAITTS(
            utterances: utterances,
            preferredLanguage: "en-US",
            autoplay: true
        ))
        XCTAssertEqual(resolutionCount, 1)

        viewModel.seekAITTS(toSentenceIdentifier: "s4", shouldPlay: false)
        viewModel.playAITTS()
        XCTAssertEqual(resolutionCount, 1)

        NotificationCenter.default.post(
            name: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
            object: nil
        )
        await Task.yield()
        viewModel.seekAITTS(toSentenceIdentifier: "s7", shouldPlay: false)
        viewModel.playAITTS()
        XCTAssertEqual(resolutionCount, 2)
    }

    private func makeRealmConfiguration(name: String = UUID().uuidString) -> Realm.Configuration {
        let realmURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
            .appendingPathExtension("realm")
        var configuration = Realm.Configuration(fileURL: realmURL)
        configuration.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let fixtureConfiguration = configuration
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfiguration)
            let sidecarExtensions = ["realm", "realm.lock", "realm.management", "realm.note"]
            for ext in sidecarExtensions {
                try? FileManager.default.removeItem(
                    at: realmURL.deletingPathExtension().appendingPathExtension(ext)
                )
            }
        }
        return configuration
    }

    func testHasContentAudioRecognizesAudioURLListsAndContentSubtitles() {
        let listOnlyEntry = FeedEntry()
        XCTAssertFalse(listOnlyEntry.hasContentAudio)

        let audioURL = URL(string: "https://example.com/audio-1.m4a")!
        listOnlyEntry.voiceAudioURLs.append(audioURL)
        XCTAssertTrue(listOnlyEntry.hasContentAudio)
        XCTAssertTrue(listOnlyEntry.hasAuthoredVoiceAudio)
        XCTAssertTrue(listOnlyEntry.hasAudio)

        let subtitleOnlyEntry = FeedEntry()
        subtitleOnlyEntry.audioSubtitlesURL = URL(string: "https://example.com/subtitles.vtt")!
        subtitleOnlyEntry.audioSubtitlesRoleRawValue = AudioSubtitlesRole.content.rawValue
        XCTAssertTrue(subtitleOnlyEntry.hasContentAudio)
        XCTAssertFalse(subtitleOnlyEntry.hasAuthoredVoiceAudio)
        XCTAssertFalse(subtitleOnlyEntry.hasAudio)
        XCTAssertEqual(
            subtitleOnlyEntry.contentSubtitleURL,
            URL(string: "https://example.com/subtitles.vtt")!
        )

        let mediaSubtitleEntry = FeedEntry()
        mediaSubtitleEntry.audioSubtitlesURL = URL(string: "https://example.com/media-subtitles.vtt")!
        mediaSubtitleEntry.audioSubtitlesRoleRawValue = AudioSubtitlesRole.media.rawValue
        XCTAssertFalse(mediaSubtitleEntry.hasContentAudio)
        XCTAssertNil(mediaSubtitleEntry.contentSubtitleURL)
    }

    func testRecordingBadgeAndAvailabilityRequirePlaybackCandidates() {
        let entry = FeedEntry()
        let ogg = URL(string: "https://example.com/voice.OGG?lang=ja")!
        let oga = URL(string: "https://example.com/alternative.oga")!
        let stream = URL(string: "https://example.com/stream?name=voice.ogg")!
        entry.voiceAudioURL = ogg
        entry.voiceAudioURLs.append(oga)
        XCTAssertTrue(entry.hasContentAudio)
        XCTAssertTrue(entry.hasAuthoredVoiceAudio)
        XCTAssertFalse(entry.hasAudio)
        XCTAssertEqual(entry.resolvedVoiceAudioURLs, [ogg, oga])
        let availability = ReaderAudioAvailabilitySnapshot(
            contentURL: nil, pageURL: URL(string: "https://example.com/article")!,
            isReaderModeContent: true, recordedAudioURLs: [ogg], currentRecordedMediaURL: oga
        )
        XCTAssertFalse(availability.hasRecordedAudio)
        XCTAssertTrue(availability.canReadAloud)

        entry.voiceAudioURLs.append(stream)
        XCTAssertTrue(entry.hasAudio)
        XCTAssertEqual(entry.playableVoiceAudioURLs, [stream])
    }

    func testCopyReaderMediaStatePromotesFirstListAudioURLAndCopiesSubtitles() {
        let source = FeedEntry()
        let voiceFrameURL = URL(string: "https://example.com/frame")!
        let firstAudioURL = URL(string: "https://example.com/audio-1.m4a")!
        let secondAudioURL = URL(string: "https://example.com/audio-2.m4a")!
        let subtitleURL = URL(string: "https://example.com/subtitles.vtt")!

        source.voiceFrameUrl = voiceFrameURL
        source.voiceAudioURLs.append(firstAudioURL)
        source.voiceAudioURLs.append(secondAudioURL)
        source.audioSubtitlesURL = subtitleURL

        let bookmark = Bookmark()
        source.copyReaderMediaState(
            to: bookmark,
            preservingExistingVoiceAudioURL: false,
            defaultAudioSubtitlesRole: .content
        )

        XCTAssertEqual(bookmark.voiceFrameUrl, voiceFrameURL)
        XCTAssertEqual(bookmark.voiceAudioURL, firstAudioURL)
        XCTAssertEqual(Array(bookmark.voiceAudioURLs), [firstAudioURL, secondAudioURL])
        XCTAssertEqual(bookmark.audioSubtitlesURL, subtitleURL)
        XCTAssertEqual(bookmark.audioSubtitlesRole, .content)
        XCTAssertEqual(bookmark.contentSubtitleURL, subtitleURL)
    }

    @MainActor
    func testBookmarkAndHistoryRecordCopyFeedEntryCollectionMetadata() async throws {
        let configuration = makeRealmConfiguration()
        let previousBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = previousHistoryConfiguration
        }

        let entry = FeedEntry()
        entry.url = URL(string: "https://example.com/listing")!
        entry.title = "Listing"
        entry.readerContentKind = .contentListing
        entry.feedEntryCollectionKey = "feed|scheme|issue-38"
        entry.feedEntryCollectionScheme = "https://example.com/feed.atom#collections"
        entry.feedEntryCollectionTerm = "issue-38"
        entry.feedEntryCollectionTitle = "Issue 38"
        entry.updateCompoundKey()

        try await entry.addBookmark(realmConfiguration: configuration)
        _ = try await entry.addHistoryRecord(realmConfiguration: configuration, pageURL: entry.url)

        let realm = try await Realm(configuration: configuration)
        let bookmark = try XCTUnwrap(realm.objects(Bookmark.self).first)
        XCTAssertEqual(bookmark.readerContentKind, .contentListing)
        XCTAssertEqual(bookmark.feedEntryCollectionKey, "feed|scheme|issue-38")
        XCTAssertEqual(bookmark.feedEntryCollectionScheme, "https://example.com/feed.atom#collections")
        XCTAssertEqual(bookmark.feedEntryCollectionTerm, "issue-38")
        XCTAssertEqual(bookmark.feedEntryCollectionTitle, "Issue 38")

        let historyRecord = try XCTUnwrap(realm.objects(HistoryRecord.self).first)
        XCTAssertEqual(historyRecord.readerContentKind, .contentListing)
        XCTAssertEqual(historyRecord.feedEntryCollectionKey, "feed|scheme|issue-38")
        XCTAssertEqual(historyRecord.feedEntryCollectionScheme, "https://example.com/feed.atom#collections")
        XCTAssertEqual(historyRecord.feedEntryCollectionTerm, "issue-38")
        XCTAssertEqual(historyRecord.feedEntryCollectionTitle, "Issue 38")
    }

    func testResolvedVoiceAudioURLsPreservesVoiceAudioURLAndAdditionalListEntries() {
        let entry = FeedEntry()
        let primaryAudioURL = URL(string: "https://example.com/audio-primary.m4a")!
        let fallbackAudioURL = URL(string: "https://example.com/audio-fallback.m4a")!
        let alternateAudioURL = URL(string: "https://example.com/audio-alt.m4a")!

        entry.voiceAudioURL = primaryAudioURL
        entry.voiceAudioURLs.append(fallbackAudioURL)
        entry.voiceAudioURLs.append(alternateAudioURL)

        XCTAssertEqual(
            entry.resolvedVoiceAudioURLs,
            [primaryAudioURL, fallbackAudioURL, alternateAudioURL]
        )
    }

    @MainActor
    func testHasPlayableMediaForCurrentSourceRecognizesResolvedVoiceAudioURLLists() {
        let viewModel = ReaderMediaPlayerViewModel()
        viewModel.playbackSource = .recordedAudio

        XCTAssertTrue(
            viewModel.hasPlayableMediaForCurrentSource(
                contentVoiceAudioURLs: [URL(string: "https://example.com/audio-only-in-list.m4a")!],
                hasLoadedRecordedMedia: false,
                currentRecordedMediaURL: nil
            )
        )
    }

    @MainActor
    func testCancelAutoplayRequestClearsPendingToken() {
        let viewModel = ReaderMediaPlayerViewModel()
        viewModel.playbackSource = .aiTextToSpeech
        viewModel.requestAutoplay()

        XCTAssertNotNil(viewModel.autoplayRequestToken)

        viewModel.cancelAutoplayRequest(reason: "unit-test")

        XCTAssertNil(viewModel.autoplayRequestToken)
    }

    @MainActor
    func testTransitionToRecordedAudioPresentationStopsAITTSAndClearsAutoplay() {
        let viewModel = ReaderMediaPlayerViewModel()
        XCTAssertTrue(
            viewModel.presentAITTS(
                utterances: [
                    ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One."),
                    ReaderTTSUtterance(sentenceIdentifier: "s2", text: "Two."),
                ],
                preferredLanguage: "en-US",
                autoplay: false
            )
        )
        viewModel.requestAutoplay()

        viewModel.transitionToRecordedAudioPresentation(reason: "unit-test")

        XCTAssertEqual(viewModel.playbackSource, .recordedAudio)
        XCTAssertTrue(viewModel.isMediaPlayerPresented)
        XCTAssertNil(viewModel.autoplayRequestToken)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertFalse(viewModel.isPlaying)
    }

    @MainActor
    func testEbookSectionChangeInvalidatesPreparedReadAloudWithoutAffectingSameSection() {
        let viewModel = ReaderMediaPlayerViewModel()
        XCTAssertTrue(
            viewModel.presentAITTS(
                utterances: [ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One.")],
                preferredLanguage: "en-US",
                ebookSectionIndex: 4,
                autoplay: false
            )
        )

        viewModel.invalidateReadAloudForEbookSectionChange(4)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertTrue(viewModel.isMediaPlayerPresented)

        viewModel.invalidateReadAloudForEbookSectionChange(5)
        XCTAssertFalse(viewModel.hasPreparedAITTS)
        XCTAssertFalse(viewModel.isMediaPlayerPresented)
    }

    @MainActor
    func testClosingReadAloudRetainsPreparedQueueForManualResume() {
        let viewModel = ReaderMediaPlayerViewModel()
        XCTAssertTrue(
            viewModel.presentAITTS(
                utterances: [ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One.")],
                preferredLanguage: "en-US",
                autoplay: false
            )
        )

        viewModel.closePlaybackPresentation()

        XCTAssertFalse(viewModel.isMediaPlayerPresented)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
    }

    @MainActor
    func testBackgroundPauseKeepsReadAloudPreparedForManualResume() {
        let viewModel = ReaderMediaPlayerViewModel()
        XCTAssertTrue(
            viewModel.presentAITTS(
                utterances: [ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One.")],
                preferredLanguage: "en-US",
                autoplay: false
            )
        )
        viewModel.isPlaying = true

        viewModel.pauseReadAloudForBackgroundIfNeeded()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertTrue(viewModel.isMediaPlayerPresented)
    }

    @MainActor
    func testSeekingReadAloudToEndClearsSavedResumePosition() async throws {
        let viewModel = ReaderMediaPlayerViewModel()
        let content = HistoryRecord()
        content.url = URL(string: "https://example.com/read-aloud-end")!
        content.compoundKey = "read-aloud-end-\(UUID().uuidString)"
        var state = WebViewState.empty
        state.pageURL = content.url
        try await viewModel.onNavigationCommitted(content: content, newState: state)
        let utterances = [
            ReaderTTSUtterance(sentenceIdentifier: "s1", text: "One."),
            ReaderTTSUtterance(sentenceIdentifier: "s2", text: "Two."),
        ]
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))
        viewModel.seekAITTS(toProgressValue: 1, shouldPlay: false)
        viewModel.seekAITTS(toProgressValue: 2, shouldPlay: false)

        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))

        XCTAssertEqual(viewModel.ttsProgressValue, 0)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "s1")
    }

    @MainActor
    func testAddBookmarkCopiesMediaMetadataForUnmanagedContent() async throws {
        let configuration = makeRealmConfiguration()
        let previousBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = previousHistoryConfiguration
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration

        let entry = FeedEntry()
        entry.url = URL(string: "https://example.com/articles/test")!
        entry.updateCompoundKey()
        entry.voiceFrameUrl = URL(string: "https://example.com/frame")!
        entry.voiceAudioURLs.append(URL(string: "https://example.com/audio-1.m4a")!)
        entry.voiceAudioURLs.append(URL(string: "https://example.com/audio-2.m4a")!)
        entry.audioSubtitlesURL = URL(string: "https://example.com/subtitles.vtt")!

        try await entry.addBookmark(realmConfiguration: configuration)

        let realm = try await Realm(configuration: configuration)
        let bookmark = try XCTUnwrap(realm.objects(Bookmark.self).first)
        XCTAssertEqual(bookmark.voiceFrameUrl, entry.voiceFrameUrl)
        XCTAssertEqual(bookmark.voiceAudioURL, URL(string: "https://example.com/audio-1.m4a")!)
        XCTAssertEqual(
            Array(bookmark.voiceAudioURLs),
            [
                URL(string: "https://example.com/audio-1.m4a")!,
                URL(string: "https://example.com/audio-2.m4a")!,
            ]
        )
        XCTAssertEqual(bookmark.audioSubtitlesURL, URL(string: "https://example.com/subtitles.vtt")!)
        XCTAssertEqual(bookmark.audioSubtitlesRole, AudioSubtitlesRole.content)
    }

    @RealmBackgroundActor
    func testAddHistoryRecordReplacesStaleVoiceAudioURLLists() async throws {
        let configuration = makeRealmConfiguration()
        let previousBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = previousHistoryConfiguration
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration

        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
        let content = FeedEntry()
        content.url = URL(string: "https://example.com/articles/history")!
        content.updateCompoundKey()
        content.rssContainsFullContent = true
        content.voiceAudioURL = URL(string: "https://example.com/old-audio.m4a")!
        content.voiceAudioURLs.append(URL(string: "https://example.com/old-audio.m4a")!)
        try await realm.asyncWrite {
            realm.add(content, update: .modified)
        }

        _ = try await content.addHistoryRecord(
            realmConfiguration: configuration,
            pageURL: content.url
        )

        try await realm.asyncWrite {
            content.voiceAudioURL = URL(string: "https://example.com/new-audio-1.m4a")!
            content.voiceAudioURLs.removeAll()
            content.voiceAudioURLs.append(URL(string: "https://example.com/new-audio-1.m4a")!)
            content.voiceAudioURLs.append(URL(string: "https://example.com/new-audio-2.m4a")!)
            content.audioSubtitlesURL = URL(string: "https://example.com/new-subtitles.vtt")!
        }

        _ = try await content.addHistoryRecord(
            realmConfiguration: configuration,
            pageURL: content.url
        )

        let historyRecord = try XCTUnwrap(realm.objects(HistoryRecord.self).first)
        XCTAssertEqual(historyRecord.voiceAudioURL, URL(string: "https://example.com/new-audio-1.m4a")!)
        XCTAssertEqual(
            Array(historyRecord.voiceAudioURLs),
            [
                URL(string: "https://example.com/new-audio-1.m4a")!,
                URL(string: "https://example.com/new-audio-2.m4a")!,
            ]
        )
        XCTAssertEqual(historyRecord.audioSubtitlesURL, URL(string: "https://example.com/new-subtitles.vtt")!)
        XCTAssertEqual(historyRecord.audioSubtitlesRole, AudioSubtitlesRole.content)
    }

    func testShortDurationRejectsIndefiniteAndOutOfRangeMediaLengths() {
        for duration in [Double.infinity, -Double.infinity, Double.nan, Double.greatestFiniteMagnitude, Double(Int.max), -1, 0] {
            XCTAssertNil(ReaderDateFormatter.shortDurationString(from: duration))
        }
    }

    func testShortDurationRetainsFiniteMetadataFormatting() {
        XCTAssertEqual(ReaderDateFormatter.shortDurationString(from: 59), "1m")
        XCTAssertEqual(ReaderDateFormatter.shortDurationString(from: 3600), "1h")
        XCTAssertEqual(ReaderDateFormatter.shortDurationString(from: 86_400), "1d")
    }

    @MainActor
    func testAddBookmarkFromManagedHistoryRecordAndContentFileCopiesMetadataAndPreservesExisting() async throws {
        let configuration = makeRealmConfiguration()
        let previousBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = previousHistoryConfiguration
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration

        let realm = try await Realm(configuration: configuration)
        let articleURL = URL(string: "https://example.com/managed-history-bookmark")!
        let history = HistoryRecord()
        history.url = articleURL
        history.title = "History Article"
        history.author = "Natsume Soseki"
        history.voiceFrameUrl = URL(string: "https://example.com/frame")!
        history.voiceAudioURL = URL(string: "https://example.com/audio-1.m4a")!
        history.voiceAudioURLs.append(objectsIn: [
            URL(string: "https://example.com/audio-1.m4a")!,
            URL(string: "https://example.com/audio-2.m4a")!,
        ])
        history.audioSubtitlesURL = URL(string: "https://example.com/subtitles.vtt")!
        history.audioSubtitlesRoleRawValue = AudioSubtitlesRole.media.rawValue
        history.redditTranslationsUrl = URL(string: "https://reddit.com/r/japanese/comments/1")!
        history.redditTranslationsTitle = "Discussion"
        history.autoOpenMediaPlayer = true
        history.rssURLs.append(URL(string: "https://example.com/rss.xml")!)
        history.rssTitles.append("Example Feed")
        history.isRSSAvailable = true
        history.meaningfulContentMinLength = 250
        history.injectEntryImageIntoHeader = true
        history.displayPublicationDate = false
        history.updateCompoundKey()

        try realm.write { realm.add(history) }

        try await history.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        let bookmark = try XCTUnwrap(
            realm.objects(Bookmark.self).filter("url == %@", articleURL.absoluteString).first
        )
        XCTAssertEqual(bookmark.author, "Natsume Soseki")
        XCTAssertEqual(bookmark.voiceFrameUrl, URL(string: "https://example.com/frame")!)
        XCTAssertEqual(bookmark.voiceAudioURL, URL(string: "https://example.com/audio-1.m4a")!)
        XCTAssertEqual(Array(bookmark.voiceAudioURLs), [
            URL(string: "https://example.com/audio-1.m4a")!,
            URL(string: "https://example.com/audio-2.m4a")!,
        ])
        XCTAssertEqual(bookmark.audioSubtitlesURL, URL(string: "https://example.com/subtitles.vtt")!)
        XCTAssertEqual(bookmark.audioSubtitlesRole, .media)
        XCTAssertEqual(bookmark.redditTranslationsUrl, URL(string: "https://reddit.com/r/japanese/comments/1")!)
        XCTAssertEqual(bookmark.redditTranslationsTitle, "Discussion")
        XCTAssertTrue(bookmark.autoOpenMediaPlayer)
        XCTAssertEqual(Array(bookmark.rssURLs), [URL(string: "https://example.com/rss.xml")!])
        XCTAssertEqual(Array(bookmark.rssTitles), ["Example Feed"])
        XCTAssertTrue(bookmark.isRSSAvailable)
        XCTAssertEqual(bookmark.meaningfulContentMinLength, 250)
        XCTAssertTrue(bookmark.injectEntryImageIntoHeader)
        XCTAssertFalse(bookmark.displayPublicationDate)

        // A managed ContentFile with populated metadata copies it onto a new Bookmark.
        let fileURL = URL(string: "reader-file://file/book.epub")!
        let contentFile = ContentFile()
        contentFile.url = fileURL
        contentFile.title = "Book File"
        contentFile.author = "Dazai Osamu"
        contentFile.voiceAudioURL = URL(string: "https://example.com/book-audio.m4a")!
        contentFile.meaningfulContentMinLength = 120
        contentFile.injectEntryImageIntoHeader = true
        contentFile.displayPublicationDate = false
        contentFile.updateCompoundKey()
        try realm.write { realm.add(contentFile) }

        try await contentFile.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        let fileBookmark = try XCTUnwrap(
            realm.objects(Bookmark.self).filter("url == %@", fileURL.absoluteString).first
        )
        XCTAssertEqual(fileBookmark.author, "Dazai Osamu")
        XCTAssertEqual(fileBookmark.voiceAudioURL, URL(string: "https://example.com/book-audio.m4a")!)
        XCTAssertEqual(fileBookmark.meaningfulContentMinLength, 120)
        XCTAssertTrue(fileBookmark.injectEntryImageIntoHeader)
        XCTAssertFalse(fileBookmark.displayPublicationDate)

        // Re-bookmarking from a managed ContentFile with empty author/RSS/media must not wipe existing bookmark metadata.
        let sparseFile = ContentFile()
        sparseFile.url = articleURL
        sparseFile.title = "History Article"
        sparseFile.injectEntryImageIntoHeader = true
        sparseFile.displayPublicationDate = false
        sparseFile.updateCompoundKey()
        try realm.write { realm.add(sparseFile) }

        try await sparseFile.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        XCTAssertEqual(bookmark.author, "Natsume Soseki")
        XCTAssertEqual(bookmark.voiceAudioURL, URL(string: "https://example.com/audio-1.m4a")!)
        XCTAssertEqual(Array(bookmark.rssURLs), [URL(string: "https://example.com/rss.xml")!])
        XCTAssertTrue(bookmark.isRSSAvailable)
        XCTAssertEqual(bookmark.meaningfulContentMinLength, 250)

        // Re-bookmarking from a managed source with partial media metadata must merge only
        // the populated fields and must not wipe unrelated media fields on the existing bookmark.
        let updatedFrameURL = URL(string: "https://example.com/updated-frame")!
        try realm.write {
            sparseFile.voiceFrameUrl = updatedFrameURL
            sparseFile.redditTranslationsTitle = "Updated Discussion"
        }

        try await sparseFile.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        XCTAssertEqual(bookmark.voiceFrameUrl, updatedFrameURL)
        XCTAssertEqual(bookmark.voiceAudioURL, URL(string: "https://example.com/audio-1.m4a")!)
        XCTAssertEqual(Array(bookmark.voiceAudioURLs), [
            URL(string: "https://example.com/audio-1.m4a")!,
            URL(string: "https://example.com/audio-2.m4a")!,
        ])
        XCTAssertEqual(bookmark.audioSubtitlesURL, URL(string: "https://example.com/subtitles.vtt")!)
        XCTAssertEqual(bookmark.audioSubtitlesRole, .media)
        XCTAssertEqual(bookmark.redditTranslationsUrl, URL(string: "https://reddit.com/r/japanese/comments/1")!)
        XCTAssertEqual(bookmark.redditTranslationsTitle, "Updated Discussion")
        XCTAssertTrue(bookmark.autoOpenMediaPlayer)
    }

    @MainActor
    func testAddBookmarkFromUnmanagedContentPreservesExistingLiveBookmarkMetadata() async throws {
        let configuration = makeRealmConfiguration()
        let previousBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = previousHistoryConfiguration
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration

        let realm = try await Realm(configuration: configuration)
        let articleURL = URL(string: "https://example.com/unmanaged-bookmark-preserve")!
        let voiceFrameURL = URL(string: "https://example.com/frame")!
        let audioURL1 = URL(string: "https://example.com/audio-1.m4a")!
        let audioURL2 = URL(string: "https://example.com/audio-2.m4a")!
        let subtitlesURL = URL(string: "https://example.com/subtitles.vtt")!
        let redditURL = URL(string: "https://reddit.com/r/japanese/comments/2")!
        let rssURL = URL(string: "https://example.com/rss.xml")!

        let existing = Bookmark()
        existing.url = articleURL
        existing.title = "Existing Article"
        existing.author = "Akutagawa Ryunosuke"
        existing.voiceFrameUrl = voiceFrameURL
        existing.voiceAudioURL = audioURL1
        existing.voiceAudioURLs.append(objectsIn: [audioURL1, audioURL2])
        existing.audioSubtitlesURL = subtitlesURL
        existing.audioSubtitlesRoleRawValue = AudioSubtitlesRole.media.rawValue
        existing.redditTranslationsUrl = redditURL
        existing.redditTranslationsTitle = "Original Discussion"
        existing.autoOpenMediaPlayer = true
        existing.rssURLs.append(rssURL)
        existing.rssTitles.append("Example Feed")
        existing.isRSSAvailable = true
        existing.meaningfulContentMinLength = 250
        existing.updateCompoundKey()
        try realm.write { realm.add(existing) }

        let unmanagedHistory = HistoryRecord()
        unmanagedHistory.url = articleURL
        unmanagedHistory.title = "Existing Article"
        unmanagedHistory.autoOpenMediaPlayer = false
        unmanagedHistory.updateCompoundKey()
        XCTAssertNil(unmanagedHistory.realm)

        try await unmanagedHistory.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        let bookmark = try XCTUnwrap(
            realm.objects(Bookmark.self).filter("url == %@", articleURL.absoluteString).first
        )
        XCTAssertTrue(bookmark.autoOpenMediaPlayer)
        XCTAssertEqual(bookmark.voiceFrameUrl, voiceFrameURL)
        XCTAssertEqual(bookmark.voiceAudioURL, audioURL1)
        XCTAssertEqual(Array(bookmark.voiceAudioURLs), [audioURL1, audioURL2])
        XCTAssertEqual(bookmark.audioSubtitlesURL, subtitlesURL)
        XCTAssertEqual(bookmark.audioSubtitlesRole, .media)
        XCTAssertEqual(bookmark.redditTranslationsUrl, redditURL)
        XCTAssertEqual(bookmark.redditTranslationsTitle, "Original Discussion")
        XCTAssertEqual(bookmark.author, "Akutagawa Ryunosuke")
        XCTAssertEqual(Array(bookmark.rssURLs), [rssURL])
        XCTAssertEqual(Array(bookmark.rssTitles), ["Example Feed"])
        XCTAssertTrue(bookmark.isRSSAvailable)
        XCTAssertEqual(bookmark.meaningfulContentMinLength, 250)

        let unmanagedBookmark = Bookmark()
        unmanagedBookmark.url = articleURL
        unmanagedBookmark.title = "Existing Article"
        unmanagedBookmark.autoOpenMediaPlayer = false
        unmanagedBookmark.updateCompoundKey()
        XCTAssertNil(unmanagedBookmark.realm)

        try await unmanagedBookmark.addBookmark(realmConfiguration: configuration)
        await realm.asyncRefresh()

        XCTAssertTrue(bookmark.autoOpenMediaPlayer)
        XCTAssertEqual(bookmark.voiceAudioURL, audioURL1)
        XCTAssertEqual(Array(bookmark.voiceAudioURLs), [audioURL1, audioURL2])
        XCTAssertEqual(bookmark.author, "Akutagawa Ryunosuke")
        XCTAssertEqual(bookmark.meaningfulContentMinLength, 250)
    }
}
