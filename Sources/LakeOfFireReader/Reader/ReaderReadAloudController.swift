import AVFoundation
import JapaneseLanguageTools

@MainActor
protocol ReaderReadAloudAudioSessionLease: AnyObject {
    func release() throws
}

extension ManabiSpokenAudioSessionLease: ReaderReadAloudAudioSessionLease {}

@MainActor
protocol ReaderSpeechSynthesizing: AnyObject {
    var delegate: (any AVSpeechSynthesizerDelegate)? { get set }
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }

    func speak(_ utterance: AVSpeechUtterance)
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    func continueSpeaking() -> Bool
}

extension AVSpeechSynthesizer: ReaderSpeechSynthesizing {}

/// Owns the system speech dependency so read-aloud orchestration can be tested
/// independently from `AVSpeechSynthesizer` timing and installed voices.
@MainActor
final class ReaderReadAloudController {
    private enum SynthesizerState {
        case pending(@MainActor () -> any ReaderSpeechSynthesizing)
        case ready(any ReaderSpeechSynthesizing)
    }

    private var state: SynthesizerState
    private weak var pendingDelegate: (any AVSpeechSynthesizerDelegate)?

    // Keep the system speech service off the startup path until speech is enqueued.
    init(synthesizerFactory: @escaping @MainActor () -> any ReaderSpeechSynthesizing = { AVSpeechSynthesizer() }) {
        state = .pending(synthesizerFactory)
    }

    init(synthesizer: any ReaderSpeechSynthesizing) {
        state = .ready(synthesizer)
    }

    private var synthesizer: (any ReaderSpeechSynthesizing)? {
        guard case let .ready(synthesizer) = state else { return nil }
        return synthesizer
    }

    var delegate: (any AVSpeechSynthesizerDelegate)? {
        get {
            guard let synthesizer else { return pendingDelegate }
            return synthesizer.delegate
        }
        set {
            if let synthesizer {
                synthesizer.delegate = newValue
            } else {
                pendingDelegate = newValue
            }
        }
    }

    var isSpeaking: Bool { synthesizer?.isSpeaking ?? false }
    var isPaused: Bool { synthesizer?.isPaused ?? false }

    func speak(_ utterance: AVSpeechUtterance) {
        let synthesizer: any ReaderSpeechSynthesizing
        switch state {
        case let .ready(readySynthesizer):
            synthesizer = readySynthesizer
        case let .pending(makeSynthesizer):
            synthesizer = makeSynthesizer()
            state = .ready(synthesizer)
            let delegate = pendingDelegate
            pendingDelegate = nil
            synthesizer.delegate = delegate
        }
        synthesizer.speak(utterance)
    }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer?.stopSpeaking(at: boundary) ?? false
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer?.pauseSpeaking(at: boundary) ?? false
    }

    func continueSpeaking() -> Bool {
        synthesizer?.continueSpeaking() ?? false
    }
}
