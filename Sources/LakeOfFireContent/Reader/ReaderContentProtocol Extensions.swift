import Foundation
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps

public enum ReaderRecordedAudioFormat {
    public static func isPlaybackCandidate(_ url: URL) -> Bool {
        // Extensionless streams still need the player's normal format probing.
        switch url.pathExtension.lowercased() {
        case "ogg", "oga": return false
        default: return true
        }
    }
}

public extension ReaderContentProtocol {
    /// The authored URLs stay available in `resolvedVoiceAudioURLs`.
    var playableVoiceAudioURLs: [URL] {
        resolvedVoiceAudioURLs.filter(ReaderRecordedAudioFormat.isPlaybackCandidate)
    }

#if DEBUG
    var hasTranscriptTracerVideoSource: Bool {
        contentSubtitleURL != nil && !playableVoiceAudioURLs.isEmpty
    }
#endif

    @MainActor
    public var locationShortName: String? {
        if url.absoluteString == "about:blank" {
            return "Home"
        } else if url.isNativeReaderView {
            return nil
        } else if ["http", "https"].contains(url.scheme?.lowercased()) {
            return url.host
        } else {
            return titleForDisplay
        }
    }

    func isHome(categorySelection: String?) -> Bool {
        return url.absoluteString == "about:blank" && (categorySelection ?? "home") == "home"
    }

    @MainActor
    func writeAllRelatedAsync(_ block: @escaping (Realm, any ReaderContentProtocol) -> Void) async throws {
        let targetURL = url

        try await { @RealmBackgroundActor in
            try await ReaderContentLoader.updateContent(url: targetURL) { object in
                guard let realm = object.realm else { return false }
                block(realm, object)
                return true
            }
        }()
    }
}
