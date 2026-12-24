import Foundation
import AVFoundation
import LakeOfFireCore
import LakeOfFireContent

public enum ReaderPlaybackSource: String, Sendable {
    case recordedAudio
    case aiTextToSpeech
}

public enum ReaderPlaybackFailure: Equatable, Identifiable, Sendable {
    case readAloudPreparation(String)
    case readAloudContinuation(String)
    case recordedAudio(String)

    public var id: String {
        switch self {
        case .readAloudPreparation: return "readAloudPreparation"
        case .readAloudContinuation: return "readAloudContinuation"
        case .recordedAudio: return "recordedAudio"
        }
    }

    public var message: String {
        switch self {
        case .readAloudPreparation(let message),
             .readAloudContinuation(let message),
             .recordedAudio(let message):
            return message
        }
    }
}

public enum ReaderReadAloudPreparationState: Equatable, Sendable {
    case idle
    case preparing
    case failed(String)
}

public struct ReaderTTSUtterance: Equatable, Sendable {
    public let sentenceIdentifier: String
    public let text: String

    public init(sentenceIdentifier: String, text: String) {
        self.sentenceIdentifier = sentenceIdentifier
        self.text = text
    }
}

public enum AITTSMarkerApplyResultEvaluator {
    public static func didApply(from rawResult: Any?) -> Bool {
        if let boolResult = rawResult as? Bool { return boolResult }
        if let numberResult = rawResult as? NSNumber { return numberResult.boolValue }
        return false
    }
}

public enum ReaderTTSProgressEvaluator {
    /// AVSpeech uses UTF-16 offsets. Foundation's word enumeration handles
    /// unspaced Japanese and keeps a seek out of the middle of a grapheme.
    static func wordStart(in text: String, fraction: Double) -> Int {
        guard fraction > 0, fraction < 1, !text.isEmpty else { return 0 }
        let target = Int(fraction * Double(text.utf16.count))
        guard target > 0 else { return 0 }
        var offset = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, range, _, stop in
            let start = range.lowerBound.utf16Offset(in: text)
            if start > target {
                stop = true
            } else {
                offset = start
            }
        }
        // A single long token (or no enumerated words) must not turn a
        // forward seek into a restart. Keep a composed character intact.
        if target - offset > 16 {
            return (text as NSString).rangeOfComposedCharacterSequence(at: target).location
        }
        return offset
    }

    public static func fraction(text: String, spokenRange: NSRange?) -> Double {
        guard let spokenRange,
              spokenRange.location != NSNotFound,
              spokenRange.location >= 0,
              spokenRange.length >= 0 else { return 0 }
        let textLength = text.utf16.count
        guard textLength > 0 else { return 0 }
        let (sum, overflowed) = spokenRange.location.addingReportingOverflow(spokenRange.length)
        let spokenEnd = min(max(overflowed ? Int.max : sum, 0), textLength)
        return min(max(Double(spokenEnd) / Double(textLength), 0), 1)
    }
}

public enum ReaderReadAloudSettings {
    public static let rateKey = "readAloudSpeechRate"
    public static let voiceIdentifierKey = "readAloudVoiceIdentifier"
    public static let defaultRate = Double(AVSpeechUtteranceDefaultSpeechRate)
    // AVSpeech rates are nonlinear. Approximate presets based on rendered
    // buffer durations relative to defaultRate for Kyoko and Samantha.
    // Preserve existing raw preferences, including 0.45 (same step as 0.4).
    public static let speeds: [(rate: Double, multiplier: Double)] = [
        (0.19, 0.7), (0.35, 0.8), (0.40, 0.9), (defaultRate, 1),
        (0.52, 1.1), (0.53, 1.2), (0.55, 1.3), (0.57, 1.4),
        (0.59, 1.5), (0.60, 1.6), (0.63, 1.7), (0.65, 1.8),
        (0.67, 2), (0.72, 2.25), (0.75, 2.5), (0.85, 3)
    ]

    public static let supportedRateRange = 0.19...0.85

    public static func normalizedRate(_ rate: Double) -> Double {
        guard rate.isFinite else { return defaultRate }
        return min(max(rate, supportedRateRange.lowerBound), supportedRateRange.upperBound)
    }

    public static func speed(for rate: Double) -> (rate: Double, multiplier: Double) {
        let rate = normalizedRate(rate)
        if rate >= 0.36 && rate < 0.46 { return (0.40, 0.9) }
        return speeds.min { abs($0.rate - rate) < abs($1.rate - rate) } ?? (defaultRate, 1)
    }
}

public enum ReaderReadAloudAvailability {
    public static func isAvailable(
        contentURL: URL?,
        pageURL: URL,
        isReaderModeContent: Bool
    ) -> Bool {
        if pageURL.isEBookURL { return true }
        let resolvedURL = contentURL ?? pageURL
        return !resolvedURL.isNativeReaderView && isReaderModeContent
    }
}

public struct ReaderAudioAvailabilitySnapshot: Equatable, Sendable {
    public let hasRecordedAudio: Bool
    public let canReadAloud: Bool

    public var hasAnyPlayableAudio: Bool { hasRecordedAudio || canReadAloud }

    public init(
        contentURL: URL?,
        pageURL: URL,
        isReaderModeContent: Bool,
        recordedAudioURLs: [URL],
        hasLoadedRecordedMedia: Bool = false,
        currentRecordedMediaURL: URL? = nil
    ) {
        hasRecordedAudio = hasLoadedRecordedMedia
            || currentRecordedMediaURL.map(ReaderRecordedAudioFormat.isPlaybackCandidate) == true
            || recordedAudioURLs.contains(where: ReaderRecordedAudioFormat.isPlaybackCandidate)
        canReadAloud = ReaderReadAloudAvailability.isAvailable(
            contentURL: contentURL,
            pageURL: pageURL,
            isReaderModeContent: isReaderModeContent
        )
    }
}
