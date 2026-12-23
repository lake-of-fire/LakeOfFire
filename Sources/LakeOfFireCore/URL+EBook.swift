import Foundation

public extension URL {
    var isEBookURL: Bool {
        let path = URLComponents(url: self, resolvingAgainstBaseURL: false)?.path ?? self.path
        let pathExtension = NSString(string: path).pathExtension
        return (isFileURL || scheme == "https" || scheme == "http" || scheme == "ebook" || scheme == "ebook-url")
            && pathExtension.lowercased() == "epub"
    }
}

public enum EBookWritingDirectionPreference {
    public static let globalStorageKey = "bookWritingDirectionSetting"
    public static let perBookStorageKey = "bookWritingDirectionOverrides"
    public static let overridesRevisionKey = "bookWritingDirectionOverridesRevision"
    private static let validRawValues: Set<String> = ["original", "horizontal", "vertical"]

    public static func canonicalBookKey(for url: URL?) -> String? {
        guard var candidate = url else { return nil }
        if candidate.isReaderURLLoaderURL {
            guard let unwrapped = candidate.readerContentURL else { return nil }
            candidate = unwrapped
        }
        if let components = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
           components.scheme?.lowercased() == "ebook",
           components.host?.lowercased() == "ebook",
           components.path == "/processed-section",
           let sourceURLString = components.queryItems?.first(where: { $0.name == "sourceURL" })?.value,
           let sourceURL = URL(string: sourceURLString) {
            candidate = sourceURL
        }
        if var components = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
           let scheme = components.scheme?.lowercased(),
           let host = components.host?.lowercased(),
           (scheme == "ebook" && host == "ebook") || (scheme == "reader-file" && host == "file"),
           components.user == nil,
           components.password == nil,
           components.port == nil,
           components.percentEncodedPath.hasPrefix("/load/local/")
               || components.percentEncodedPath.hasPrefix("/load/icloud/") {
            guard NSString(string: components.path).pathExtension.lowercased() == "epub" else {
                return nil
            }
            components.scheme = "reader-file"
            components.host = "file"
            components.query = nil
            components.fragment = nil
            return components.url?.absoluteString
        }
        guard candidate.isEBookURL else { return nil }
        if var components = URLComponents(url: candidate, resolvingAgainstBaseURL: false) {
            components.fragment = nil
            return components.url?.absoluteString ?? candidate.removingFragmentIfNeeded().absoluteString
        }
        return candidate.removingFragmentIfNeeded().absoluteString
    }

    public static func defaultRawValue(in defaults: UserDefaults = .standard) -> String {
        guard let raw = defaults.string(forKey: globalStorageKey), validRawValues.contains(raw) else {
            return "original"
        }
        return raw
    }

    public static func overrideRawValue(for bookURL: URL?, in defaults: UserDefaults = .standard) -> String? {
        guard let key = canonicalBookKey(for: bookURL),
              let overrides = defaults.dictionary(forKey: perBookStorageKey) as? [String: String],
              let raw = overrides[key],
              validRawValues.contains(raw) else {
            return nil
        }
        return raw
    }

    public static func resolvedRawValue(for bookURL: URL?, in defaults: UserDefaults = .standard) -> String {
        overrideRawValue(for: bookURL, in: defaults) ?? defaultRawValue(in: defaults)
    }

    public static func setOverrideRawValue(
        _ rawValue: String?,
        for bookURL: URL?,
        in defaults: UserDefaults = .standard
    ) {
        guard let key = canonicalBookKey(for: bookURL) else { return }
        var overrides = (defaults.dictionary(forKey: perBookStorageKey) as? [String: String]) ?? [:]
        if let rawValue, validRawValues.contains(rawValue), rawValue != defaultRawValue(in: defaults) {
            overrides[key] = rawValue
        } else {
            overrides.removeValue(forKey: key)
        }
        if overrides.isEmpty {
            defaults.removeObject(forKey: perBookStorageKey)
        } else {
            defaults.set(overrides, forKey: perBookStorageKey)
        }
        defaults.set(defaults.integer(forKey: overridesRevisionKey) &+ 1, forKey: overridesRevisionKey)
    }
}
