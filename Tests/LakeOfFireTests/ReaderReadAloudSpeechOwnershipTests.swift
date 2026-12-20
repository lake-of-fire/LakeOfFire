import AVFoundation
import Combine
import XCTest
import SwiftUIWebView
import LakeOfFireContent
@testable import JapaneseLanguageTools
@testable import LakeOfFireReader

@MainActor
final class ReaderReadAloudSpeechOwnershipTests: XCTestCase {

    func testInternalRefreshPreservesSpeechButSameKeyReloadRetiresIt() async throws {
        let model = makeModel(synthesizer: SpeechOwnershipTestSpeechSynthesizer(),
                              lease: SpeechOwnershipTestAudioSessionLease())
        let entry = FeedEntry()
        entry.url = URL(string: "https://example.com/article")!
        try await model.onNavigationCommitted(content: entry, newState: .empty)
        let original = model.currentContentLoadID
        XCTAssertTrue(model.presentAITTS(utterances: utterances, autoplay: false))
        model.recordLookupAITTSSuspension(wasPlaying: true)
        let revision = model.playbackInteractionRevision
        try await model.onNavigationCommitted(content: entry, newState: .empty, startsNewDocument: false)
        XCTAssertEqual(model.currentContentLoadID, original)
        XCTAssertEqual(model.playbackInteractionRevision, revision)
        XCTAssertTrue(model.hasPreparedAITTS)
        XCTAssertTrue(model.isMediaPlayerPresented)

        try await model.onNavigationCommitted(content: entry, newState: .empty)
        XCTAssertNotEqual(model.currentContentLoadID, original)
        XCTAssertFalse(model.hasPreparedAITTS)
        XCTAssertFalse(model.consumeLookupAITTSResumeRequest())
        model.registerPlaybackStart(contentKey: entry.compoundKey, contentLoadID: original)
        XCTAssertFalse(model.hasStartedPlaybackForCurrentContent)
        model.registerPlaybackStart(contentKey: entry.compoundKey, contentLoadID: model.currentContentLoadID)
        XCTAssertTrue(model.hasStartedPlaybackForCurrentContent)
    }

    func testAutomaticRefreshBelongsToOneIssuedNavigationAndPlaybackLoad() throws {
        let model = makeModel(synthesizer: SpeechOwnershipTestSpeechSynthesizer(),
                              lease: SpeechOwnershipTestAudioSessionLease())
        model.registerPlaybackStart(contentKey: "article")
        let navigator = WebViewNavigator()
        let request = URLRequest(url: URL(string: "https://example.com/article")!)
        navigator.load(request)
        let intent = try XCTUnwrap(navigator.issuedNavigationIdentity)
        model.retainPlaybackForAutomaticRefresh(
            contentKey: "article", contentLoadID: model.currentContentLoadID,
            intent: intent, contentIsCurrent: { true }
        )
        XCTAssertTrue(model.isAutomaticPlaybackRefresh(contentKey: "article", navigator: navigator))
        navigator.load(request)
        XCTAssertFalse(model.isAutomaticPlaybackRefresh(contentKey: "article", navigator: navigator))
        model.recordLookupRecordedAudioSuspension(wasPlaying: true)
        let preparation = try XCTUnwrap(model.beginReadAloudPreparation())
        model.invalidatePlaybackForDocumentLoad()
        XCTAssertFalse(model.isCurrentReadAloudPreparation(preparation))
        XCTAssertFalse(model.consumeLookupRecordedAudioResumeRequest())
    }

    func testAIAudioInterruptionAdvancesInteractionRevisionOncePerBoundary() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))
        let initialRevision = viewModel.ttsPlaybackInteractionRevision

        viewModel.beginReadAloudAudioInterruption()
        let beganRevision = viewModel.ttsPlaybackInteractionRevision
        viewModel.beginReadAloudAudioInterruption()

        XCTAssertEqual(beganRevision, initialRevision + 1)
        XCTAssertEqual(viewModel.ttsPlaybackInteractionRevision, beganRevision)

        viewModel.endReadAloudAudioInterruption(permitsResume: false)
        let endedRevision = viewModel.ttsPlaybackInteractionRevision
        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertEqual(endedRevision, beganRevision + 1)
        XCTAssertEqual(viewModel.ttsPlaybackInteractionRevision, endedRevision)
        XCTAssertFalse(viewModel.isPlaying)
    }

    func testPausedSeekAndPlayPauseAdvanceInteractionRevisionWithinQueue() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))
        let queueGeneration = viewModel.ttsQueueGeneration
        let initialRevision = viewModel.ttsPlaybackInteractionRevision

        viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)
        let firstSeekRevision = viewModel.ttsPlaybackInteractionRevision
        viewModel.seekAITTS(toSentenceIdentifier: "admission-1", shouldPlay: false)
        let returnedSeekRevision = viewModel.ttsPlaybackInteractionRevision
        XCTAssertGreaterThan(firstSeekRevision, initialRevision)
        XCTAssertGreaterThan(returnedSeekRevision, firstSeekRevision)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")

        viewModel.playAITTS()
        let playRevision = viewModel.ttsPlaybackInteractionRevision
        viewModel.pauseAITTS()
        let pauseRevision = viewModel.ttsPlaybackInteractionRevision

        XCTAssertGreaterThan(playRevision, returnedSeekRevision)
        XCTAssertGreaterThan(pauseRevision, playRevision)
        XCTAssertEqual(viewModel.ttsQueueGeneration, queueGeneration)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertFalse(viewModel.isPlaying)
    }

    func testAudioInterruptionRetiresPreparationBeforeReadAloudSourceSwitch() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        XCTAssertEqual(viewModel.playbackSource, .recordedAudio)
        let retiredPreparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())

        viewModel.beginReadAloudAudioInterruption()

        XCTAssertFalse(viewModel.isPreparingReadAloud)
        XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(retiredPreparation))
        XCTAssertNil(viewModel.readAloudErrorMessage)
        viewModel.endReadAloudAudioInterruption(permitsResume: true)
        XCTAssertEqual(viewModel.playbackSource, .recordedAudio)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.utterances.isEmpty)

        let successor = try XCTUnwrap(viewModel.beginReadAloudPreparation())
        viewModel.failReadAloudPreparation(retiredPreparation, message: "Retired preparation failed")
        XCTAssertTrue(viewModel.isCurrentReadAloudPreparation(successor))
        XCTAssertNil(viewModel.readAloudErrorMessage)
        viewModel.completeReadAloudPreparation(retiredPreparation)
        XCTAssertTrue(viewModel.isCurrentReadAloudPreparation(successor))

        viewModel.completeReadAloudPreparation(successor)
        XCTAssertFalse(viewModel.isPreparingReadAloud)
    }

    func testAudioInterruptionPreservesExistingReadAloudPreparationFailure() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        let preparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())
        let message = "Prepared text unavailable"
        viewModel.failReadAloudPreparation(preparation, message: message)

        viewModel.beginReadAloudAudioInterruption()
        viewModel.endReadAloudAudioInterruption(permitsResume: false)

        XCTAssertEqual(viewModel.readAloudErrorMessage, message)
        XCTAssertFalse(viewModel.isPreparingReadAloud)
        XCTAssertFalse(viewModel.isPlaying)
    }

    func testSpeechSynthesizerIsCreatedOnceAfterAudioSessionAdmission() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        var creations = 0
        var audioSessionAttempts = 0
        var allowsAudioSession = false
        let controller = ReaderReadAloudController(synthesizerFactory: {
            creations += 1
            return synthesizer
        })
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: controller,
            readAloudAudioSessionLeaseFactory: {
                audioSessionAttempts += 1
                guard allowsAudioSession else { throw SpeechOwnershipTestFailure.rejected }
                return lease
            },
            readAloudVoiceResolver: { _, _ in nil }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }

        XCTAssertTrue(controller.delegate === viewModel)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(controller.isPaused)
        XCTAssertFalse(controller.stopSpeaking(at: .immediate))
        XCTAssertFalse(controller.pauseSpeaking(at: .immediate))
        XCTAssertFalse(controller.continueSpeaking())
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))
        XCTAssertEqual(creations, 0)
        XCTAssertEqual(audioSessionAttempts, 0)

        viewModel.playAITTS()
        XCTAssertEqual(audioSessionAttempts, 1)
        XCTAssertEqual(creations, 0)
        XCTAssertFalse(viewModel.isPlaying)

        allowsAudioSession = true
        synthesizer.onSpeak = { [weak synthesizer, weak viewModel] in
            XCTAssertTrue(synthesizer?.delegate === viewModel)
        }
        viewModel.playAITTS()
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.map(\.speechString), utterances.map(\.text))

        viewModel.pauseAITTS()
        viewModel.playAITTS()
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(creations, 1)

        synthesizer.delegate = nil
        XCTAssertNil(controller.delegate)
    }

    func testPendingSpeechDelegateDoesNotRetainTheMediaModel() {
        let controller = ReaderReadAloudController(synthesizerFactory: {
            XCTFail("Creating a media model must leave the synthesizer uninitialized")
            return SpeechOwnershipTestSpeechSynthesizer()
        })
        var viewModel: ReaderMediaPlayerViewModel? = ReaderMediaPlayerViewModel(readAloudController: controller)
        XCTAssertTrue(controller.delegate === viewModel)
        viewModel = nil
        XCTAssertNil(controller.delegate)
    }

#if os(iOS)
    func testAudioSessionInterruptionNotificationWithoutSenderPausesSpeech() async {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: { lease },
            readAloudVoiceResolver: { _, _ in nil }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))

        let paused = expectation(description: "Read-aloud pauses after the audio session interruption")
        let observation = viewModel.$isPlaying.dropFirst().first(where: { !$0 }).sink { _ in paused.fulfill() }
        defer { observation.cancel() }
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await fulfillment(of: [paused], timeout: 2)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(lease.releaseCount, 1)
    }
#endif

    func testAudioInterruptionResumesCurrentVisibleQueueOnlyOnce() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let count = synthesizer.utterances.count

        viewModel.beginReadAloudAudioInterruption()
        viewModel.beginReadAloudAudioInterruption()
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(lease.releaseCount, 1)
        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, count)
        viewModel.endReadAloudAudioInterruption(permitsResume: true)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, count)
    }

    func testLookupSeekAndInterruptionResumeOnceAfterBothEnd() {
        for lookupFirst in [true, false] {
            for dismissFirst in [true, false] {
                let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
                let lease = SpeechOwnershipTestAudioSessionLease()
                let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
                defer { viewModel.clearAITTSPlaybackQueue() }
                XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
                if !lookupFirst { viewModel.beginReadAloudAudioInterruption() }
                viewModel.recordLookupAITTSSuspension(wasPlaying: viewModel.isPlaying)
                viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)
                if lookupFirst { viewModel.beginReadAloudAudioInterruption() }

                if dismissFirst {
                    XCTAssertFalse(viewModel.consumeLookupAITTSResumeRequest())
                    XCTAssertFalse(viewModel.isPlaying)
                    viewModel.endReadAloudAudioInterruption(permitsResume: true)
                } else {
                    viewModel.endReadAloudAudioInterruption(permitsResume: true)
                    XCTAssertFalse(viewModel.isPlaying)
                    XCTAssertTrue(viewModel.consumeLookupAITTSResumeRequest())
                    viewModel.playAITTS()
                }

                XCTAssertTrue(viewModel.isPlaying)
                XCTAssertFalse(viewModel.consumeLookupAITTSResumeRequest())
                XCTAssertEqual(synthesizer.utterances.count, 3)
                XCTAssertEqual(synthesizer.utterances.last?.speechString, utterances[1].text)
                XCTAssertEqual(lease.releaseCount, 1)
            }
        }
    }

    func testDeniedResumeOrNewPauseRevokesPendingLookupAndInterruption() {
        for reason in ["denied", "pause", "background"] {
            let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
            let lease = SpeechOwnershipTestAudioSessionLease()
            let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
            defer { viewModel.clearAITTSPlaybackQueue() }
            XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
            viewModel.recordLookupAITTSSuspension(wasPlaying: viewModel.isPlaying)
            viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)
            viewModel.beginReadAloudAudioInterruption()
            if reason == "pause" { viewModel.pauseAITTS() }
            if reason == "background" { viewModel.pauseReadAloudForBackgroundIfNeeded() }
            viewModel.endReadAloudAudioInterruption(permitsResume: reason != "denied")

            XCTAssertFalse(viewModel.consumeLookupAITTSResumeRequest(), reason)
            XCTAssertFalse(viewModel.isPlaying, reason)
            XCTAssertEqual(synthesizer.utterances.count, 2, reason)
            XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2", reason)
        }
    }

    func testPausingInitialPreparationDoesNotPauseRecordedPlayback() throws {
        let viewModel = makeModel(
            synthesizer: SpeechOwnershipTestSpeechSynthesizer(), lease: SpeechOwnershipTestAudioSessionLease()
        )
        viewModel.isPlaying = true
        for background in [false, true] {
            let preparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())
            if background {
                viewModel.pauseReadAloudForBackgroundIfNeeded()
            } else {
                viewModel.pauseAITTS()
            }
            XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(preparation))
            XCTAssertTrue(viewModel.isPlaying)
            XCTAssertEqual(viewModel.playbackSource, .recordedAudio)
        }
    }

    func testPauseWithdrawsBothPendingAndDispatchedChapterAdvance() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: terminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, viewModel.ttsQueueGeneration)
        let preparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())

        viewModel.pauseAITTS()

        XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(preparation))
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testClosingDuringAudioInterruptionDoesNotResumeHiddenPreparedQueue() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        viewModel.beginReadAloudAudioInterruption()
        viewModel.closePlaybackPresentation()
        let count = synthesizer.utterances.count

        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.playbackSource, .aiTextToSpeech)
        XCTAssertFalse(viewModel.isMediaPlayerPresented)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertEqual(synthesizer.utterances.count, count)
        XCTAssertEqual(lease.releaseCount, 1)
        viewModel.transitionToReadAloudPresentation()
        viewModel.playAITTS()
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertGreaterThan(synthesizer.utterances.count, count)
    }

    func testNewPlaybackIntentRetiresInterruptedResumeWithoutClearingPreparedQueue() {
        for intent in ["pause", "seek", "replacement"] {
            let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
            let lease = SpeechOwnershipTestAudioSessionLease()
            let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
            defer { viewModel.clearAITTSPlaybackQueue() }
            XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
            viewModel.beginReadAloudAudioInterruption()
            switch intent {
            case "pause":
                viewModel.pauseAITTS()
            case "seek":
                viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)
            default:
                XCTAssertTrue(viewModel.configureAITTSQueue(utterances: [
                    ReaderTTSUtterance(sentenceIdentifier: "replacement", text: "新しい文章です。")
                ]))
            }
            let count = synthesizer.utterances.count
            let sentence = viewModel.ttsCurrentSentenceIdentifier

            viewModel.endReadAloudAudioInterruption(permitsResume: true)

            XCTAssertTrue(viewModel.hasPreparedAITTS, intent)
            XCTAssertFalse(viewModel.isPlaying, intent)
            XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, sentence, intent)
            XCTAssertEqual(synthesizer.continueCount, 0, intent)
            XCTAssertEqual(synthesizer.utterances.count, count, intent)
            XCTAssertEqual(lease.releaseCount, 1, intent)
        }
    }

    func testExplicitPlayWaitsForPermittedInterruptionEnd() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        viewModel.beginReadAloudAudioInterruption()
        XCTAssertNil(viewModel.beginReadAloudPreparation())
        viewModel.playAITTS()
        let count = synthesizer.utterances.count
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)

        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, count)
    }

    func testTerminalFinishDuringInterruptionRetainsCursorAndRebuildsAfterPermittedResume() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        viewModel.beginReadAloudAudioInterruption()
        let count = synthesizer.utterances.count
        let completion = viewModel.ttsPlaybackCompletionGeneration
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)

        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertEqual(synthesizer.utterances.count, count + 1)
        let rebuiltTerminal = try XCTUnwrap(synthesizer.utterances.last)
        XCTAssertFalse(rebuiltTerminal === terminal)
        XCTAssertEqual(rebuiltTerminal.speechString, utterances[1].text)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        viewModel.speechSynthesizer(callbackSource, didFinish: rebuiltTerminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
    }

    func testTerminalFinishDuringSynchronousPausePreservesSavedCursorAndRebuilds() throws {
        let (defaults, positionsKey, contentKey, storageKey) = makeSavedPositionFixture()

        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        viewModel.registerPlaybackStart(contentKey: contentKey)
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        let savedPosition = defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber
        XCTAssertEqual(savedPosition?.doubleValue, 1)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        synthesizer.onPause = { [weak viewModel] in
            viewModel?.speechSynthesizer(callbackSource, didFinish: terminal)
        }

        viewModel.pauseAITTS()

        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(
            (defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue,
            1
        )
        XCTAssertEqual(lease.releaseCount, 1)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)
        let rebuiltTerminal = try XCTUnwrap(synthesizer.utterances.last)
        XCTAssertFalse(rebuiltTerminal === terminal)
        XCTAssertEqual(rebuiltTerminal.speechString, utterances[1].text)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
    }

    func testResumeRechecksLeaseAfterSynchronousContinueAndRefill() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let resumedLease = SpeechOwnershipTestAudioSessionLease()
        let retryLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let leases = [firstLease, resumedLease, retryLease]
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                defer { acquisitions += 1 }
                return leases[acquisitions]
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let originalCount = synthesizer.utterances.count
        viewModel.pauseAITTS()
        XCTAssertEqual(firstLease.releaseCount, 1)
        synthesizer.onContinue = { [weak viewModel] in viewModel?.pauseAITTS() }

        viewModel.playAITTS()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, originalCount)
        XCTAssertEqual(resumedLease.releaseCount, 1)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 2)
        XCTAssertEqual(synthesizer.utterances.count, originalCount)
        XCTAssertEqual(retryLease.releaseCount, 0)
    }


    func testInitialAdmissionFailurePreservesQueueAndRetryAcquiresOneLease() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        var acquisitionCount = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitionCount += 1
                if acquisitionCount == 1 { throw SpeechOwnershipTestFailure.rejected }
                return lease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }

        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        XCTAssertEqual(acquisitionCount, 1)
        XCTAssertTrue(synthesizer.utterances.isEmpty)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsUtteranceCount, 2)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, 0)
        XCTAssertEqual(lease.releaseCount, 0)

        viewModel.playAITTS()

        XCTAssertEqual(acquisitionCount, 2, "A failed acquisition must leave no held lease that skips retry.")
        XCTAssertEqual(synthesizer.utterances.map(\.speechString), utterances.map(\.text))
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(lease.releaseCount, 0)

        viewModel.stopAITTSIfNeeded()
        viewModel.clearAITTSPlaybackQueue()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testPausedResumeFailureDoesNotContinueAndRetryPreservesPreparedQueue() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let resumedLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitionCount = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitionCount += 1
                if acquisitionCount == 2 { throw SpeechOwnershipTestFailure.rejected }
                return acquisitionCount == 1 ? firstLease : resumedLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let generation = viewModel.ttsQueueGeneration
        let queuedUtterances = synthesizer.utterances

        viewModel.pauseAITTS()

        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(firstLease.releaseCount, 1)

        viewModel.playAITTS()

        XCTAssertEqual(acquisitionCount, 2)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsQueueGeneration, generation)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertEqual(synthesizer.utterances.count, queuedUtterances.count)
        XCTAssertEqual(resumedLease.releaseCount, 0)

        viewModel.playAITTS()

        XCTAssertEqual(acquisitionCount, 3)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertFalse(synthesizer.isPaused)
        XCTAssertEqual(synthesizer.utterances.count, queuedUtterances.count)
        XCTAssertEqual(viewModel.ttsQueueGeneration, generation)

        viewModel.clearAITTSPlaybackQueue()
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(resumedLease.releaseCount, 1)
    }

    func testObsoleteQueueCallbacksDoNotReleaseReplacementLeaseOrPublishCompletion() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let replacementLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitionCount = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitionCount += 1
                return acquisitionCount == 1 ? firstLease : replacementLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let obsoleteUtterance = try XCTUnwrap(synthesizer.utterances.first)
        let completionGeneration = viewModel.ttsPlaybackCompletionGeneration

        XCTAssertTrue(viewModel.presentAITTS(
            utterances: [ReaderTTSUtterance(sentenceIdentifier: "replacement", text: "次の文章です。")],
            autoplay: true
        ))
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(acquisitionCount, 2)

        let callbackSynthesizer = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSynthesizer, didFinish: obsoleteUtterance)
        viewModel.speechSynthesizer(callbackSynthesizer, didCancel: obsoleteUtterance)

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "replacement")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completionGeneration)
        XCTAssertEqual(replacementLease.releaseCount, 0)

        viewModel.stopAITTSIfNeeded()
        viewModel.clearAITTSPlaybackQueue()

        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(replacementLease.releaseCount, 1)
    }

#if DEBUG
    func testStoppingReadAloudPreservesAnotherSharedAudioOwner() throws {
        ManabiSpokenAudioSession.resetForTesting()
        defer { ManabiSpokenAudioSession.resetForTesting() }
        var activations = [ManabiSpokenAudioIntent]()
        var deactivationCount = 0
        ManabiSpokenAudioSession.activationOverrideForTesting = { activations.append($0) }
        ManabiSpokenAudioSession.deactivationOverrideForTesting = { deactivationCount += 1 }
        let recordedAudioLease = try ManabiSpokenAudioSession.acquire(.recordedAudio)
        defer { try? recordedAudioLease.release() }
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer)
        )
        defer { viewModel.clearAITTSPlaybackQueue() }

        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        XCTAssertEqual(ManabiSpokenAudioSession.activeLeaseCountForTesting, 2)
        XCTAssertEqual(activations, [.recordedAudio])

        viewModel.stopAITTSIfNeeded()
        viewModel.clearAITTSPlaybackQueue()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(ManabiSpokenAudioSession.activeLeaseCountForTesting, 1)
        XCTAssertEqual(deactivationCount, 0)

        try recordedAudioLease.release()
        XCTAssertEqual(ManabiSpokenAudioSession.activeLeaseCountForTesting, 0)
        XCTAssertEqual(deactivationCount, 1)
    }
#endif


    func testPausedSeekRejectsTerminalFinishDeliveredSynchronouslyByStop() throws {
        try checkPausedSeekStopCallback(finish: true)
    }

    func testPausedSeekRejectsStopCancellationAndLaterOldCallbacks() throws {
        try checkPausedSeekStopCallback(finish: false)
    }

    private func checkPausedSeekStopCallback(finish: Bool) throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let resumedLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? lease : resumedLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        viewModel.pauseAITTS()
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(lease.releaseCount, 1)
        let completed = viewModel.ttsPlaybackCompletionGeneration
        var stopCallbackCount = 0
        synthesizer.onStop = { [weak viewModel] in
            stopCallbackCount += 1
            guard let viewModel else { return }
            let callbackSource = AVSpeechSynthesizer()
            if finish {
                viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
            } else {
                viewModel.speechSynthesizer(callbackSource, didCancel: first)
            }
        }

        viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)

        XCTAssertEqual(stopCallbackCount, 1, "The regression must reenter the real delegate during stop.")
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completed)
        let countAfterSeek = synthesizer.utterances.count
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didStart: first)
        viewModel.speechSynthesizer(callbackSource,
                                  willSpeakRangeOfSpeechString: NSRange(location: 1, length: 1),
                                  utterance: first)
        viewModel.speechSynthesizer(callbackSource, didContinue: first)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        viewModel.speechSynthesizer(callbackSource, didCancel: terminal)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completed)
        XCTAssertEqual(synthesizer.utterances.count, countAfterSeek)
        XCTAssertEqual(lease.releaseCount, 1)

        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.count, countAfterSeek + 1)
        let current = try XCTUnwrap(synthesizer.utterances.last)
        XCTAssertFalse(current === terminal)
        viewModel.speechSynthesizer(callbackSource, didFinish: current)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completed + 1)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(resumedLease.releaseCount, 1)
    }

    func testFailedPausedResumeRejectsDelayedPositiveCallbacksUntilLeaseRetry() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let resumedLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                if acquisitions == 2 { throw SpeechOwnershipTestFailure.rejected }
                return acquisitions == 1 ? firstLease : resumedLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let delayed = try XCTUnwrap(synthesizer.utterances.last)
        viewModel.pauseAITTS()
        let progress = viewModel.ttsProgressValue
        let sentence = viewModel.ttsCurrentSentenceIdentifier
        let generation = viewModel.ttsQueueGeneration
        let completion = viewModel.ttsPlaybackCompletionGeneration
        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(resumedLease.releaseCount, 0)

        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didStart: delayed)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, sentence)
        XCTAssertEqual(viewModel.ttsProgressValue, progress)
        viewModel.speechSynthesizer(callbackSource,
                                  willSpeakRangeOfSpeechString: NSRange(location: 1, length: 1),
                                  utterance: delayed)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, sentence)
        XCTAssertEqual(viewModel.ttsProgressValue, progress)
        viewModel.speechSynthesizer(callbackSource, didContinue: delayed)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsQueueGeneration, generation)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(resumedLease.releaseCount, 0)

        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 3)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.count, 2)
        // The same physical utterance remains valid after a successful lease retry.
        viewModel.speechSynthesizer(callbackSource, didStart: delayed)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        viewModel.speechSynthesizer(callbackSource,
                                  willSpeakRangeOfSpeechString: NSRange(location: 1, length: 1),
                                  utterance: delayed)
        XCTAssertGreaterThan(viewModel.ttsProgressValue, 1)
        viewModel.speechSynthesizer(callbackSource, didPause: delayed)
        XCTAssertFalse(viewModel.isPlaying)
        viewModel.speechSynthesizer(callbackSource, didContinue: delayed)
        XCTAssertTrue(viewModel.isPlaying)
        viewModel.clearAITTSPlaybackQueue()
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(resumedLease.releaseCount, 1)
    }

    func testRestoreRejectsNonFiniteOrOutOfRangeSavedPositions() {
        let (defaults, positionsKey, contentKey, storageKey) = makeSavedPositionFixture()
        let viewModel = makeModel(
            synthesizer: SpeechOwnershipTestSpeechSynthesizer(), lease: SpeechOwnershipTestAudioSessionLease()
        )
        viewModel.registerPlaybackStart(contentKey: contentKey)
        let invalidPositions: [Double] = [
            .nan, .infinity, -.infinity, .greatestFiniteMagnitude, -1, Double(utterances.count)
        ]
        for position in invalidPositions {
            var positions = defaults.dictionary(forKey: positionsKey) ?? [:]
            positions[storageKey] = position
            defaults.set(positions, forKey: positionsKey)
            XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: false))
            XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, utterances[0].sentenceIdentifier)
            XCTAssertEqual(viewModel.ttsProgressValue, 0)
            XCTAssertNil(defaults.dictionary(forKey: positionsKey)?[storageKey])
        }
    }

    func testIntermediateFinishRestoresNextSentenceBeforeDidStartAndRejectsObsoletePersistence() throws {
        let defaults = UserDefaults.standard
        let positionsKey = "readerReadAloudPlaybackPositions"
        let contentKey = "speech-finish-checkpoint-\(UUID().uuidString)"
        let storageKey = "\(contentKey)|article"
        let hadPositions = defaults.object(forKey: positionsKey) != nil
        XCTAssertNil(defaults.dictionary(forKey: positionsKey)?[storageKey])
        defer {
            // Remove only this test's entry, preserving other contents' positions.
            var positions = defaults.dictionary(forKey: positionsKey) ?? [:]
            positions.removeValue(forKey: storageKey)
            if positions.isEmpty && !hadPositions {
                defaults.removeObject(forKey: positionsKey)
            } else {
                defaults.set(positions, forKey: positionsKey)
            }
        }
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        viewModel.registerPlaybackStart(contentKey: contentKey)
        let queue = utterances + [
            ReaderTTSUtterance(sentenceIdentifier: "checkpoint-3", text: "三文目です。"),
            ReaderTTSUtterance(sentenceIdentifier: "checkpoint-4", text: "最後の文章です。"),
        ]
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        XCTAssertEqual((defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue, 0)
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let obsoleteNext = synthesizer.utterances[1]
        let obsoleteTerminal = try XCTUnwrap(synthesizer.utterances.last)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let callbackSource = AVSpeechSynthesizer()

        // The fake synthesizer never sends didStart, including for the next sentence.
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual((defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue, 1)
        let restoredSynthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let restoredLease = SpeechOwnershipTestAudioSessionLease()
        let restored = makeModel(synthesizer: restoredSynthesizer, lease: restoredLease)
        defer { restored.clearAITTSPlaybackQueue() }
        restored.registerPlaybackStart(contentKey: contentKey)
        XCTAssertTrue(restored.presentAITTS(utterances: queue, autoplay: false))
        XCTAssertEqual(restored.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(restored.ttsProgressValue, 1)
        XCTAssertTrue(restoredSynthesizer.utterances.isEmpty)

        // A newer seek persists its position and retires the old utterance map.
        viewModel.seekAITTS(toSentenceIdentifier: "checkpoint-4", shouldPlay: false)
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        viewModel.speechSynthesizer(callbackSource, didFinish: obsoleteNext)
        viewModel.speechSynthesizer(callbackSource, didFinish: obsoleteTerminal)
        XCTAssertEqual((defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue, 3)
        XCTAssertTrue(restored.presentAITTS(utterances: queue, autoplay: false))
        XCTAssertEqual(restored.ttsCurrentSentenceIdentifier, "checkpoint-4")
        XCTAssertEqual(restored.ttsProgressValue, 3)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(restoredLease.releaseCount, 0)
    }

    func testCurrentCompletionAdvancesOnceAndDuplicateCallbacksAreInert() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        let queue = [utterances[0], ReaderTTSUtterance(
            sentenceIdentifier: "admission-2", text: "👩🏽‍💻とe\u{301}の文章です。")]
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(lease.releaseCount, 0)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsProgressValue, viewModel.ttsProgressUpperBound)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
        XCTAssertEqual(lease.releaseCount, 1)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        viewModel.speechSynthesizer(callbackSource, didCancel: terminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testObsoleteCallbacksCannotRefillReplacementWindowButCurrentFinishDoes() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let replacementLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? firstLease : replacementLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let obsolete = try XCTUnwrap(synthesizer.utterances.first)
        let replacement = (0..<10).map {
            ReaderTTSUtterance(sentenceIdentifier: "window-\($0)", text: "窓の文章\($0)です。")
        }
        XCTAssertTrue(viewModel.presentAITTS(utterances: replacement, autoplay: true))
        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, 10) // Old2 plus current window8.
        let firstCurrent = synthesizer.utterances[2]
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: obsolete)
        viewModel.speechSynthesizer(callbackSource, didCancel: obsolete)
        XCTAssertEqual(synthesizer.utterances.count, 10)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "window-0")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(replacementLease.releaseCount, 0)
        viewModel.speechSynthesizer(callbackSource, didFinish: firstCurrent)
        XCTAssertEqual(synthesizer.utterances.count, 11)
        XCTAssertEqual(synthesizer.utterances.last?.speechString, replacement[8].text)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "window-1")
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(replacementLease.releaseCount, 0)
        viewModel.speechSynthesizer(callbackSource, didFinish: firstCurrent)
        XCTAssertEqual(synthesizer.utterances.count, 11)
    }

    func testCurrentCancellationStillStopsCurrentPlaybackWithoutInventingCompletion() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(
            utterances: [utterances[0]], autoplay: true))
        let current = try XCTUnwrap(synthesizer.utterances.first)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        synthesizer.becomeIdle()
        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didCancel: current)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        viewModel.clearAITTSPlaybackQueue()
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testUnpausableSpeechReleasesLeaseAndRebuildsOnExplicitPlay() throws {
        for queuedButIdle in [false, true] {
            let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
            let lease = SpeechOwnershipTestAudioSessionLease()
            let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
            defer { viewModel.clearAITTSPlaybackQueue() }
            XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
            let terminal = try XCTUnwrap(synthesizer.utterances.last)
            if queuedButIdle { synthesizer.becomeIdle() }
            synthesizer.refusesPause = true

            viewModel.pauseAITTS()
            viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: terminal)

            XCTAssertFalse(viewModel.isPlaying)
            XCTAssertFalse(synthesizer.isSpeaking)
            XCTAssertEqual(lease.releaseCount, 1)
            XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
            XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
            viewModel.playAITTS()
            XCTAssertTrue(viewModel.isPlaying)
            XCTAssertEqual(synthesizer.utterances.dropFirst(2).map(\.speechString), utterances.map(\.text))
        }
    }

    func testTerminalLeaseReleaseCannotCompleteAnImmediateReplay() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        lease.onRelease = { viewModel.playAITTS() }

        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: terminal)

        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testPausedCancellationRebuildsFromRetainedCursorOnPlay() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        viewModel.pauseAITTS()
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")

        viewModel.speechSynthesizer(callbackSource, didCancel: terminal)

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertEqual(synthesizer.utterances.count, 3)
        let rebuilt = try XCTUnwrap(synthesizer.utterances.last)
        XCTAssertFalse(rebuilt === terminal)
        XCTAssertEqual(rebuilt.speechString, utterances[1].text)
    }

    func testIdleCancellationReleasesLeaseAndRebuildsFromRetainedCursor() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        synthesizer.becomeIdle()

        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didCancel: first)

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.count, 4)
        XCTAssertEqual(Array(synthesizer.utterances.suffix(2)).map(\.speechString), utterances.map(\.text))
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
    }

    func testIdleCancellationPreservesSuccessorStartedByPlaybackObserver() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let cancelledLease = SpeechOwnershipTestAudioSessionLease()
        let successorLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? cancelledLease : successorLease
            })
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let cancelled = try XCTUnwrap(synthesizer.utterances.first)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        var didReplay = false
        let playbackObserver = viewModel.$isPlaying.sink { playing in
            guard !playing, !didReplay else { return }
            didReplay = true
            viewModel.pauseAITTS()
            viewModel.playAITTS()
        }
        defer { playbackObserver.cancel() }
        synthesizer.becomeIdle()
        let callbackSource = AVSpeechSynthesizer()

        viewModel.speechSynthesizer(callbackSource, didCancel: cancelled)

        XCTAssertTrue(didReplay)
        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(cancelledLease.releaseCount, 1)
        XCTAssertEqual(successorLease.releaseCount, 0)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.count, 4)
        let successor = try XCTUnwrap(synthesizer.utterances.dropFirst(2).first)
        viewModel.speechSynthesizer(callbackSource, didFinish: successor)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
    }

    func testIdleCancellationPreservesSuccessorStartedByLeaseRelease() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let cancelledLease = SpeechOwnershipTestAudioSessionLease()
        let successorLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? cancelledLease : successorLease
            })
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let cancelled = try XCTUnwrap(synthesizer.utterances.first)
        cancelledLease.onRelease = { viewModel.playAITTS() }
        synthesizer.becomeIdle()

        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didCancel: cancelled)

        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(cancelledLease.releaseCount, 1)
        XCTAssertEqual(successorLease.releaseCount, 0)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.utterances.count, 4)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
    }

    func testDelayedFinishAfterRefusedResumeRebuildsFromRetainedCursor() throws {
        let (defaults, positionsKey, contentKey, storageKey) = makeSavedPositionFixture()

        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let resumedLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                if acquisitions == 2 { throw SpeechOwnershipTestFailure.rejected }
                return acquisitions == 1 ? firstLease : resumedLease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        viewModel.registerPlaybackStart(contentKey: contentKey)
        let queue = windowedUtterances
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        XCTAssertEqual(synthesizer.utterances.count, 8)
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let generation = viewModel.ttsQueueGeneration
        let completion = viewModel.ttsPlaybackCompletionGeneration
        viewModel.pauseAITTS()
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(firstLease.releaseCount, 1)
        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertFalse(viewModel.isPlaying)

        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertEqual(synthesizer.utterances.count, 8)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[0].sentenceIdentifier)
        XCTAssertEqual(viewModel.ttsProgressValue, 0)
        XCTAssertEqual((defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue, 0)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)

        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 3)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertTrue(viewModel.isPlaying)
        let rebuilt = Array(synthesizer.utterances.dropFirst(8))
        XCTAssertEqual(rebuilt.map(\.speechString), queue.prefix(8).map(\.text))
        let rebuiltFirst = try XCTUnwrap(rebuilt.first)
        XCTAssertFalse(rebuiltFirst === first)
        XCTAssertEqual(viewModel.ttsQueueGeneration, generation)

        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertEqual(viewModel.ttsProgressValue, 0)
        XCTAssertEqual(synthesizer.utterances.count, 16)
        viewModel.speechSynthesizer(callbackSource, didFinish: rebuiltFirst)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[1].sentenceIdentifier)
        XCTAssertEqual(viewModel.ttsProgressValue, 1)
        XCTAssertEqual((defaults.dictionary(forKey: positionsKey)?[storageKey] as? NSNumber)?.doubleValue, 1)
        XCTAssertEqual(synthesizer.utterances.last?.speechString, queue[8].text)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(resumedLease.releaseCount, 0)
    }

    func testFinishRefillLosingLeaseRetainsCursorAndRebuilds() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        let queue = windowedUtterances
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        synthesizer.onSpeak = { [weak viewModel] in viewModel?.pauseAITTS() }

        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: first)

        XCTAssertEqual(synthesizer.utterances.count, 9)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[0].sentenceIdentifier)
        XCTAssertEqual(viewModel.ttsProgressValue, 0)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertEqual(synthesizer.utterances.dropFirst(9).map(\.speechString), queue.prefix(8).map(\.text))
    }

    func testResumeRefillLosingLeaseStopsEnqueueAndPreservesNativePause() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        let queue = windowedUtterances
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        let callbackSource = AVSpeechSynthesizer()
        // Native cancellation removed two pending entries without advancing the cursor.
        for utterance in synthesizer.utterances.suffix(2) {
            viewModel.speechSynthesizer(callbackSource, didCancel: utterance)
        }
        viewModel.pauseAITTS()
        synthesizer.onSpeak = { [weak viewModel] in viewModel?.pauseAITTS() }

        viewModel.playAITTS()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertEqual(synthesizer.utterances.count, 9)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[0].sentenceIdentifier)
        XCTAssertEqual(viewModel.ttsProgressValue, 0)
        XCTAssertEqual(lease.releaseCount, 2)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 2)
        XCTAssertEqual(synthesizer.utterances.count, 10)
        XCTAssertEqual(synthesizer.utterances.last?.speechString, queue[9].text)
    }

    func testContinueSpeakingFailureRebuildsQueueAndSpeaksFromCurrentUtterance() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: first)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")

        viewModel.pauseAITTS()
        XCTAssertTrue(synthesizer.isPaused)
        XCTAssertEqual(lease.releaseCount, 1)

        synthesizer.acceptsContinue = false
        viewModel.playAITTS()

        XCTAssertEqual(synthesizer.continueCount, 1)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertTrue(synthesizer.isSpeaking)
        XCTAssertFalse(synthesizer.isPaused)
        XCTAssertEqual(synthesizer.utterances.count, 3)
        XCTAssertEqual(synthesizer.utterances.last?.speechString, utterances[1].text)
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testUserInitiatedTogglePlayRecoversFromMissedInterruptionEndWhenSessionActivates() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        var allowActivation = true
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                guard allowActivation else { throw SpeechOwnershipTestFailure.rejected }
                return lease
            }
        )
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        XCTAssertEqual(acquisitions, 1)

        viewModel.beginReadAloudAudioInterruption()
        XCTAssertFalse(viewModel.isPlaying)

        // While the OS still rejects audio session activation, user toggle stays paused and keeps the interruption fence.
        allowActivation = false
        viewModel.toggleAITTSPlayPause()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 0)

        // Automatic playAITTS remains blocked because the interruption fence was not cleared.
        allowActivation = true
        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertFalse(viewModel.isPlaying)

        // Once the OS allows session activation, explicit user toggle recovers even without an .ended notification.
        viewModel.toggleAITTSPlayPause()
        XCTAssertEqual(acquisitions, 3)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(synthesizer.continueCount, 1)
    }

    func testClosingAndDocumentInvalidationClearStaleAudioInterruptionHold() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))

        // Closing presentation clears a missed-.ended hold so reopening and playing succeeds.
        viewModel.beginReadAloudAudioInterruption()
        viewModel.closePlaybackPresentation()
        viewModel.transitionToReadAloudPresentation()
        viewModel.playAITTS()
        XCTAssertTrue(viewModel.isPlaying)

        // Document load invalidation also clears a missed-.ended hold for the next document.
        viewModel.beginReadAloudAudioInterruption()
        viewModel.invalidatePlaybackForDocumentLoad()
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        XCTAssertTrue(viewModel.isPlaying)
    }

    func testSynchronousWillSpeakRangeDuringFinishRefillIsNotClobberedOnReturn() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        let queue = windowedUtterances
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let second = synthesizer.utterances[1]
        let callbackSource = AVSpeechSynthesizer()

        synthesizer.onSpeak = { [weak viewModel] in
            viewModel?.speechSynthesizer(callbackSource, didStart: second)
            viewModel?.speechSynthesizer(
                callbackSource,
                willSpeakRangeOfSpeechString: NSRange(location: 2, length: 3),
                utterance: second
            )
        }

        viewModel.speechSynthesizer(callbackSource, didFinish: first)

        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[1].sentenceIdentifier)
        XCTAssertGreaterThan(viewModel.ttsProgressValue, 1.0)
    }

    func testSynchronousDidFinishDuringFinishRefillDoesNotRevertCursor() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        let queue = windowedUtterances
        XCTAssertTrue(viewModel.presentAITTS(utterances: queue, autoplay: true))
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let second = synthesizer.utterances[1]
        let callbackSource = AVSpeechSynthesizer()

        synthesizer.onSpeak = { [weak viewModel] in
            viewModel?.speechSynthesizer(callbackSource, didFinish: second)
        }

        viewModel.speechSynthesizer(callbackSource, didFinish: first)

        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, queue[2].sentenceIdentifier)
        XCTAssertEqual(viewModel.ttsProgressValue, 2.0)
    }

    private var windowedUtterances: [ReaderTTSUtterance] {
        (0..<10).map {
            ReaderTTSUtterance(sentenceIdentifier: "refill-\($0)", text: "続きの文章\($0)です。")
        }
    }

    func testCompletionReceiptBelongsToQueueAndReplayPublishesAnotherCycleOnce() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let replayLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? firstLease : replayLease
            })
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let queueGeneration = viewModel.ttsQueueGeneration
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let first = try XCTUnwrap(synthesizer.utterances.first)
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let callbackSource = AVSpeechSynthesizer()
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)

        viewModel.speechSynthesizer(callbackSource, didFinish: first)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, queueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
        XCTAssertEqual(firstLease.releaseCount, 1)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        viewModel.speechSynthesizer(callbackSource, didCancel: terminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, queueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)

        viewModel.playAITTS()
        XCTAssertEqual(acquisitions, 2)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsQueueGeneration, queueGeneration)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration,
                     "Replay retains queue identity but retires the previous cycle's receipt")
        XCTAssertEqual(synthesizer.utterances.count, 4)
        let replayFirst = synthesizer.utterances[2]
        let replayTerminal = synthesizer.utterances[3]
        XCTAssertFalse(replayFirst === first)
        XCTAssertFalse(replayTerminal === terminal)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
        viewModel.speechSynthesizer(callbackSource, didCancel: first)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(replayLease.releaseCount, 0)

        viewModel.speechSynthesizer(callbackSource, didFinish: replayFirst)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        viewModel.speechSynthesizer(callbackSource, didFinish: replayTerminal)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, queueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 2)
        XCTAssertEqual(replayLease.releaseCount, 1)
        viewModel.speechSynthesizer(callbackSource, didFinish: replayTerminal)
        viewModel.speechSynthesizer(callbackSource, didCancel: replayTerminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 2)
        XCTAssertEqual(firstLease.releaseCount, 1)
        XCTAssertEqual(replayLease.releaseCount, 1)
    }

    func testPausedSeekRetiresHeldPreparationAndCompletionReceiptBeforeStopReentry() throws {
        for completedBeforeSeek in [false, true] {
            let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
            let firstLease = SpeechOwnershipTestAudioSessionLease()
            let resumedLease = SpeechOwnershipTestAudioSessionLease()
            var acquisitions = 0
            let viewModel = ReaderMediaPlayerViewModel(
                readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
                readAloudAudioSessionLeaseFactory: {
                    acquisitions += 1
                    return acquisitions == 1 ? firstLease : resumedLease
                })
            defer { viewModel.clearAITTSPlaybackQueue() }
            XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
            let terminal = try XCTUnwrap(synthesizer.utterances.last)
            let callbackSource = AVSpeechSynthesizer()
            if completedBeforeSeek {
                viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
                XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, viewModel.ttsQueueGeneration)
            } else {
                viewModel.pauseAITTS()
                XCTAssertTrue(synthesizer.isPaused)
            }
            XCTAssertEqual(firstLease.releaseCount, 1)
            let heldPreparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())
            XCTAssertTrue(viewModel.isCurrentReadAloudPreparation(heldPreparation))
            let queueGeneration = viewModel.ttsQueueGeneration
            let completion = viewModel.ttsPlaybackCompletionGeneration
            let queuedCount = synthesizer.utterances.count
            var stopCallbacks = 0
            synthesizer.onStop = { [weak viewModel] in
                stopCallbacks += 1
                guard let viewModel else { return }
                XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(heldPreparation))
                XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
                viewModel.speechSynthesizer(callbackSource, didFinish: terminal)
                viewModel.completeReadAloudPreparation(heldPreparation)
            }

            viewModel.seekAITTS(toSentenceIdentifier: "admission-2", shouldPlay: false)

            XCTAssertEqual(stopCallbacks, 1)
            XCTAssertFalse(viewModel.isPlaying)
            XCTAssertTrue(viewModel.hasPreparedAITTS)
            XCTAssertFalse(viewModel.isPreparingReadAloud)
            XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(heldPreparation))
            XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
            XCTAssertEqual(viewModel.ttsQueueGeneration, queueGeneration)
            XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
            XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
            XCTAssertEqual(viewModel.ttsProgressValue, 1)
            XCTAssertEqual(synthesizer.utterances.count, queuedCount)
            XCTAssertEqual(acquisitions, 1)

            let freshPreparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())
            viewModel.completeReadAloudPreparation(heldPreparation)
            viewModel.failReadAloudPreparation(heldPreparation, message: "retired continuation")
            XCTAssertTrue(viewModel.isCurrentReadAloudPreparation(freshPreparation))
            XCTAssertNil(viewModel.readAloudErrorMessage)
            viewModel.cancelReadAloudPreparation()
            viewModel.playAITTS()
            XCTAssertEqual(acquisitions, 2)
            XCTAssertTrue(viewModel.isPlaying)
            XCTAssertEqual(synthesizer.utterances.count, queuedCount + 1)
            let current = try XCTUnwrap(synthesizer.utterances.last)
            XCTAssertFalse(current === terminal)
            viewModel.speechSynthesizer(callbackSource, didFinish: current)
            XCTAssertFalse(viewModel.isPlaying)
            XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, queueGeneration)
            XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion + 1)
            XCTAssertEqual(firstLease.releaseCount, 1)
            XCTAssertEqual(resumedLease.releaseCount, 1)
        }
    }

    func testRouteDisconnectionRetiresPendingSpeechWithoutChangingRecordedPlayback() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        viewModel.isMediaPlayerPresented = true
        viewModel.isPlaying = true
        viewModel.recordLookupRecordedAudioSuspension(wasPlaying: true)
        let queueGeneration = viewModel.ttsQueueGeneration
        let preparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())

        viewModel.pauseReadAloudForDisconnectedRoute()

        XCTAssertFalse(viewModel.isCurrentReadAloudPreparation(preparation))
        XCTAssertEqual(viewModel.readAloudPreparationState, .idle)
        XCTAssertEqual(viewModel.playbackSource, .recordedAudio)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertTrue(viewModel.isMediaPlayerPresented)
        XCTAssertTrue(viewModel.consumeLookupRecordedAudioResumeRequest())
        XCTAssertEqual(viewModel.ttsQueueGeneration, queueGeneration)
        XCTAssertFalse(viewModel.hasPreparedAITTS)
        XCTAssertTrue(synthesizer.utterances.isEmpty)
        XCTAssertEqual(lease.releaseCount, 0)

        let replacement = try XCTUnwrap(viewModel.beginReadAloudPreparation())
        viewModel.completeReadAloudPreparation(preparation)
        viewModel.failReadAloudPreparation(preparation, message: "Retired preparation")
        XCTAssertTrue(viewModel.isCurrentReadAloudPreparation(replacement))
        XCTAssertNil(viewModel.readAloudErrorMessage)
    }

    func testRouteDisconnectionStopsSpeechAndPreservesPreparationFailure() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let preparation = try XCTUnwrap(viewModel.beginReadAloudPreparation())
        viewModel.failReadAloudPreparation(preparation, message: "Preparation failed")

        viewModel.pauseReadAloudForDisconnectedRoute()

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertFalse(synthesizer.isSpeaking)
        XCTAssertFalse(synthesizer.isPaused)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(lease.releaseCount, 1)
        XCTAssertEqual(viewModel.readAloudErrorMessage, "Preparation failed")
    }

    func testRouteDisconnectionRevokesSpeechResumeAfterLookupDismissal() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let queueGeneration = viewModel.ttsQueueGeneration
        viewModel.recordLookupAITTSSuspension(wasPlaying: viewModel.isPlaying)
        viewModel.seekAITTS(toSentenceIdentifier: "admission-1", shouldPlay: false)
        XCTAssertTrue(viewModel.shouldResumeAITTSAfterLookupDismissal)

        viewModel.pauseReadAloudForDisconnectedRoute()

        XCTAssertFalse(viewModel.consumeLookupAITTSResumeRequest())
        XCTAssertFalse(viewModel.isAITTSSuspendedForLookup)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertFalse(synthesizer.isSpeaking)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsQueueGeneration, queueGeneration)
    }

    func testRouteDisconnectionRevokesSpeechResumeAfterInterruption() {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        viewModel.beginReadAloudAudioInterruption()
        XCTAssertTrue(synthesizer.isPaused)
        let utteranceCount = synthesizer.utterances.count

        viewModel.pauseReadAloudForDisconnectedRoute()
        viewModel.endReadAloudAudioInterruption(permitsResume: true)

        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(synthesizer.continueCount, 0)
        XCTAssertEqual(synthesizer.utterances.count, utteranceCount)
        XCTAssertEqual(lease.releaseCount, 1)
    }

    func testRouteDisconnectionRetiresNativeCallbacksAndRetainsCurrentSentenceProgress() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let firstLease = SpeechOwnershipTestAudioSessionLease()
        let replayLease = SpeechOwnershipTestAudioSessionLease()
        var acquisitions = 0
        let viewModel = ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: {
                acquisitions += 1
                return acquisitions == 1 ? firstLease : replayLease
            })
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let callbackSource = AVSpeechSynthesizer()
        viewModel.speechSynthesizer(callbackSource,
            willSpeakRangeOfSpeechString: NSRange(location: 0, length: 1), utterance: terminal)
        let progress = viewModel.ttsProgressValue
        XCTAssertGreaterThan(progress, 1)
        XCTAssertLessThan(progress, viewModel.ttsProgressUpperBound)
        let queue = viewModel.ttsQueueGeneration
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let utteranceCount = synthesizer.utterances.count
        var stopCallbacks = 0
        synthesizer.onStop = { [weak viewModel] in
            stopCallbacks += 1
            viewModel?.speechSynthesizer(callbackSource, didFinish: terminal)
        }

        viewModel.pauseReadAloudForDisconnectedRoute()
        viewModel.speechSynthesizer(callbackSource, didStart: terminal)
        viewModel.speechSynthesizer(callbackSource,
            willSpeakRangeOfSpeechString: NSRange(location: 1, length: 1), utterance: terminal)
        viewModel.speechSynthesizer(callbackSource, didFinish: terminal)

        XCTAssertEqual(stopCallbacks, 1)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertEqual(viewModel.ttsProgressValue, progress)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-2")
        XCTAssertEqual(viewModel.ttsQueueGeneration, queue)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertEqual(synthesizer.utterances.count, utteranceCount)
        XCTAssertEqual(firstLease.releaseCount, 1)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(acquisitions, 2)
        XCTAssertEqual(synthesizer.utterances.count, utteranceCount + 1)
        let replay = try XCTUnwrap(synthesizer.utterances.last)
        XCTAssertFalse(replay === terminal)
        XCTAssertEqual(replay.speechString, terminal.speechString)
    }

    func testRouteDisconnectionWithdrawsDeferredCompletionAndPreservesReplayFromBeginning() throws {
        let synthesizer = SpeechOwnershipTestSpeechSynthesizer()
        let lease = SpeechOwnershipTestAudioSessionLease()
        let viewModel = makeModel(synthesizer: synthesizer, lease: lease)
        defer { viewModel.clearAITTSPlaybackQueue() }
        XCTAssertTrue(viewModel.presentAITTS(utterances: utterances, autoplay: true))
        let terminal = try XCTUnwrap(synthesizer.utterances.last)
        let queue = viewModel.ttsQueueGeneration
        viewModel.speechSynthesizer(AVSpeechSynthesizer(), didFinish: terminal)
        XCTAssertEqual(viewModel.ttsPlaybackCompletedQueueGeneration, queue)
        let completion = viewModel.ttsPlaybackCompletionGeneration
        let utteranceCount = synthesizer.utterances.count

        viewModel.pauseReadAloudForDisconnectedRoute()

        XCTAssertNil(viewModel.ttsPlaybackCompletedQueueGeneration)
        XCTAssertEqual(viewModel.ttsPlaybackCompletionGeneration, completion)
        XCTAssertEqual(viewModel.ttsQueueGeneration, queue)
        XCTAssertEqual(viewModel.ttsProgressValue, viewModel.ttsProgressUpperBound)
        XCTAssertTrue(viewModel.hasPreparedAITTS)
        XCTAssertFalse(viewModel.isPlaying)

        viewModel.playAITTS()

        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.ttsCurrentSentenceIdentifier, "admission-1")
        XCTAssertEqual(synthesizer.utterances.dropFirst(utteranceCount).map(\.speechString), utterances.map(\.text))
    }

    private func makeSavedPositionFixture() -> (UserDefaults, String, String, String) {
        let defaults = UserDefaults.standard
        let positionsKey = "readerReadAloudPlaybackPositions"
        let contentKey = "speech-position-\(UUID().uuidString)"
        let storageKey = "\(contentKey)|article"
        let hadPositions = defaults.object(forKey: positionsKey) != nil
        addTeardownBlock {
            let defaults = UserDefaults.standard
            var positions = defaults.dictionary(forKey: positionsKey) ?? [:]
            positions.removeValue(forKey: storageKey)
            if positions.isEmpty && !hadPositions {
                defaults.removeObject(forKey: positionsKey)
            } else {
                defaults.set(positions, forKey: positionsKey)
            }
        }
        return (defaults, positionsKey, contentKey, storageKey)
    }

    private func makeModel(
        synthesizer: SpeechOwnershipTestSpeechSynthesizer,
        lease: SpeechOwnershipTestAudioSessionLease
    ) -> ReaderMediaPlayerViewModel {
        ReaderMediaPlayerViewModel(
            readAloudController: ReaderReadAloudController(synthesizer: synthesizer),
            readAloudAudioSessionLeaseFactory: { lease })
    }

    private var utterances: [ReaderTTSUtterance] {
        [
            ReaderTTSUtterance(sentenceIdentifier: "admission-1", text: "一文目です。"),
            ReaderTTSUtterance(sentenceIdentifier: "admission-2", text: "二文目です。"),
        ]
    }
}

private enum SpeechOwnershipTestFailure: Error {
    case rejected
}

@MainActor
private final class SpeechOwnershipTestAudioSessionLease: ReaderReadAloudAudioSessionLease {
    private(set) var releaseCount = 0
    var onRelease: (() -> Void)?

    func release() throws {
        releaseCount += 1
        let callback = onRelease
        onRelease = nil
        callback?()
    }
}

@MainActor
private final class SpeechOwnershipTestSpeechSynthesizer: ReaderSpeechSynthesizing {
    weak var delegate: (any AVSpeechSynthesizerDelegate)?
    private(set) var isSpeaking = false
    private(set) var isPaused = false
    private(set) var utterances = [AVSpeechUtterance]()
    private(set) var continueCount = 0
    var acceptsContinue = true
    var onStop: (() -> Void)?
    var refusesPause = false
    var onPause: (() -> Void)?
    var onContinue: (() -> Void)?
    var onSpeak: (() -> Void)?

    func becomeIdle() {
        isSpeaking = false
        isPaused = false
    }

    func speak(_ utterance: AVSpeechUtterance) {
        utterances.append(utterance)
        isSpeaking = true
        isPaused = false
        let callback = onSpeak
        onSpeak = nil
        callback?()
    }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        let wasActive = isSpeaking || isPaused
        let callback = onStop
        onStop = nil
        callback?()
        isSpeaking = false
        isPaused = false
        return wasActive
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        guard isSpeaking, !refusesPause else { return false }
        isSpeaking = false
        isPaused = true
        let callback = onPause
        onPause = nil
        callback?()
        return true
    }

    func continueSpeaking() -> Bool {
        continueCount += 1
        guard isPaused, acceptsContinue else { return false }
        isSpeaking = true
        isPaused = false
        let callback = onContinue
        onContinue = nil
        callback?()
        return true
    }
}
