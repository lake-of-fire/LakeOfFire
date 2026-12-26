//
//  Copyright 2024 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

public class Feed {
    public var metadata: OpdsMetadata
    public var links: [Link]
    public var facets: [Facet]
    public var groups: [Group]
    public var publications: [Publication]
    public var navigation: [Link]
    public var context: [String]

    public init(title: String) {
        metadata = OpdsMetadata(title: title)
        links = []
        facets = []
        groups = []
        publications = []
        navigation = []
        context = []
    }
}

public class Facet {
    public var metadata: OpdsMetadata
    public var links: [Link]

    public init(title: String) {
        metadata = OpdsMetadata(title: title)
        links = []
    }
}

public class Group {
    public var metadata: OpdsMetadata
    public var links: [Link]
    public var publications: [Publication]
    public var navigation: [Link]

    public init(title: String) {
        metadata = OpdsMetadata(title: title)
        links = []
        publications = []
        navigation = []
    }
}

public class OpdsMetadata {
    public var title: String
    public var numberOfItem: Int?
    public var itemsPerPage: Int?
    public var modified: Date?
    public var rdfType: String?
    public var currentPage: Int?

    public init(title: String) {
        self.title = title
    }
}

public struct Publication: Hashable {
    public let metadata: Metadata
    public let links: [Link]
    public let images: [Link]

    public init(metadata: Metadata, links: [Link] = [], images: [Link] = []) {
        self.metadata = metadata
        self.links = links
        self.images = images
    }

    /// Keep the declared type paired with the HTTP resource it describes.
    public func downloadAcquisition(relativeTo baseURL: URL?, requiresEPUB: Bool) -> (url: URL, mediaType: String?)? {
        downloadAcquisition(relativeTo: baseURL, requiresEPUB: requiresEPUB) { _, _ in true }
    }

    public func downloadAcquisition(
        relativeTo baseURL: URL?,
        requiresEPUB: Bool,
        acceptsOtherMedia: (URL, String?) -> Bool
    ) -> (url: URL, mediaType: String?)? {
        for relation in [LinkRelation.opdsAcquisition, .opdsAcquisitionOpenAccess] {
            for link in links where link.rels.contains(relation) {
                guard !link.rels.contains(where: {
                    $0.isSample || $0 == .opdsAcquisitionBuy
                        || $0 == .opdsAcquisitionBorrow || $0 == .opdsAcquisitionSubscribe
                }) else { continue }
                let href = link.href.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !href.isEmpty, !href.hasPrefix("#"),
                      let url = link.url(relativeTo: baseURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      url.host?.isEmpty == false else { continue }
                let mediaType = link.type?.components(separatedBy: ";").first?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !requiresEPUB {
                    if acceptsOtherMedia(url, mediaType) { return (url, nil) }
                    continue
                }
                if mediaType == "application/epub+zip" { return (url, mediaType) }
                let isGenericType = mediaType == nil || mediaType == ""
                    || mediaType == "application/octet-stream" || mediaType == "application/zip"
                if isGenericType && url.pathExtension.lowercased() == "epub" {
                    return (url, nil)
                }
            }
        }
        return nil
    }

    init(json: [String: Any], normalizeHREF: (String) -> String = { $0 }) throws {
        guard let metadataDict = json["metadata"] as? [String: Any] else {
            throw OPDS2ParserError.invalidPublication
        }

        metadata = try Metadata(json: metadataDict, normalizeHREF: normalizeHREF)
        links = try Link.links(from: json["links"], normalizeHREF: normalizeHREF)
        images = try Link.links(from: json["images"], normalizeHREF: normalizeHREF)
    }
}

public struct Metadata: Hashable {
    public let identifier: String?
    public let title: String
    public let subtitle: String?
    public let modified: Date?
    public let published: Date?
    public let publicationCivilYear: Int?
    public let languages: [String]
    public let subjects: [Subject]
    public let authors: [Contributor]
    public let publishers: [Contributor]
    public let description: String?

    public init(
        identifier: String? = nil,
        title: String,
        subtitle: String? = nil,
        modified: Date? = nil,
        published: Date? = nil,
        languages: [String] = [],
        subjects: [Subject] = [],
        authors: [Contributor] = [],
        publishers: [Contributor] = [],
        description: String? = nil,
        publicationCivilYear: Int? = nil
    ) {
        self.identifier = identifier
        self.title = title
        self.subtitle = subtitle
        self.modified = modified
        self.published = published
        self.publicationCivilYear = publicationCivilYear
        self.languages = languages
        self.subjects = subjects
        self.authors = authors
        self.publishers = publishers
        self.description = description
    }

    init(json: [String: Any], normalizeHREF: (String) -> String = { $0 }) throws {
        guard let title = OPDSLocalizedString.resolve(from: json["title"]) else {
            throw OPDS2ParserError.missingTitle
        }
        let published = (json["published"] as? String)?.opdsPublicationDate

        self.init(
            identifier: json["identifier"] as? String,
            title: title,
            subtitle: OPDSLocalizedString.resolve(from: json["subtitle"]),
            modified: (json["modified"] as? String)?.dateFromISO8601,
            published: published?.date,
            languages: String.array(from: json["language"]),
            subjects: try Subject.array(from: json["subject"], normalizeHREF: normalizeHREF),
            authors: try Contributor.array(from: json["author"], normalizeHREF: normalizeHREF),
            publishers: try Contributor.array(from: json["publisher"], normalizeHREF: normalizeHREF),
            description: json["description"] as? String,
            publicationCivilYear: published?.civilYear
        )
    }
}

public struct Contributor: Hashable {
    public let name: String
    public let identifier: String?
    public let sortAs: String?
    public let roles: [String]
    public let position: Double?
    public let links: [Link]

    public init(
        name: String,
        identifier: String? = nil,
        sortAs: String? = nil,
        roles: [String] = [],
        position: Double? = nil,
        links: [Link] = []
    ) {
        self.name = name
        self.identifier = identifier
        self.sortAs = sortAs
        self.roles = roles
        self.position = position
        self.links = links
    }

    static func array(from json: Any?, normalizeHREF: (String) -> String = { $0 }) throws -> [Contributor] {
        guard let json else {
            return []
        }
        if let array = json as? [Any] {
            return try array.compactMap { try Contributor(json: $0, normalizeHREF: normalizeHREF) }
        }
        if let contributor = try Contributor(json: json, normalizeHREF: normalizeHREF) {
            return [contributor]
        }
        return []
    }

    init?(json: Any, normalizeHREF: (String) -> String = { $0 }) throws {
        if let name = json as? String {
            self.init(name: name)
            return
        }

        guard let dict = json as? [String: Any],
              let name = OPDSLocalizedString.resolve(from: dict["name"]) else {
            return nil
        }

        self.init(
            name: name,
            identifier: dict["identifier"] as? String,
            sortAs: dict["sortAs"] as? String,
            roles: String.array(from: dict["role"]),
            position: Double.value(from: dict["position"]),
            links: try Link.links(from: dict["links"], normalizeHREF: normalizeHREF)
        )
    }
}

public struct Subject: Hashable {
    public let name: String
    public let sortAs: String?
    public let scheme: String?
    public let code: String?
    public let links: [Link]

    public init(name: String, sortAs: String? = nil, scheme: String? = nil, code: String? = nil, links: [Link] = []) {
        self.name = name
        self.sortAs = sortAs
        self.scheme = scheme
        self.code = code
        self.links = links
    }

    static func array(from json: Any?, normalizeHREF: (String) -> String = { $0 }) throws -> [Subject] {
        guard let json else {
            return []
        }
        if let array = json as? [Any] {
            return try array.compactMap { try Subject(json: $0, normalizeHREF: normalizeHREF) }
        }
        if let subject = try Subject(json: json, normalizeHREF: normalizeHREF) {
            return [subject]
        }
        return []
    }

    init?(json: Any, normalizeHREF: (String) -> String = { $0 }) throws {
        if let name = json as? String {
            self.init(name: name)
            return
        }

        guard let dict = json as? [String: Any],
              let name = OPDSLocalizedString.resolve(from: dict["name"]) else {
            return nil
        }

        self.init(
            name: name,
            sortAs: dict["sortAs"] as? String,
            scheme: dict["scheme"] as? String,
            code: dict["code"] as? String,
            links: try Link.links(from: dict["links"], normalizeHREF: normalizeHREF)
        )
    }
}

public struct Link: Hashable {
    public let href: String
    public let type: String?
    public let title: String?
    public let rels: [LinkRelation]

    public init(href: String, type: String? = nil, title: String? = nil, rels: [LinkRelation] = [], rel: LinkRelation? = nil) {
        var rels = rels
        if let rel {
            rels.append(rel)
        }
        self.href = href
        self.type = type
        self.title = title
        self.rels = rels
    }

    init(json: [String: Any], normalizeHREF: (String) -> String = { $0 }) throws {
        guard let href = json["href"] as? String else {
            throw OPDS2ParserError.invalidLink
        }
        // OPDS 2.0 section 5.3 permits these short full-book acquisition
        // relations as aliases of the historical URI forms. Normalize at the
        // JSON boundary so exact typed relation consumers share one meaning;
        // Atom, custom relations and restricted acquisition roles are unchanged.
        let relations = LinkRelation.array(from: json["rel"]).map { relation in
            switch relation.string {
            case "acquisition": return LinkRelation.opdsAcquisition
            case "download": return LinkRelation.opdsAcquisitionOpenAccess
            default: return relation
            }
        }
        self.init(
            href: Link.isNonResourceAcquisitionReference(href, relations: relations) ? href : normalizeHREF(href),
            type: json["type"] as? String,
            title: OPDSLocalizedString.resolve(from: json["title"]),
            rels: relations
        )
    }

    static func isNonResourceAcquisitionReference(_ href: String, relations: [LinkRelation]) -> Bool {
        let reference = href.trimmingCharacters(in: .whitespacesAndNewlines)
        return relations.contains(where: \.isOPDSAcquisition)
            && (reference.isEmpty || reference.hasPrefix("#"))
    }

    public func url(relativeTo baseURL: URL?) -> URL? {
        URLHelper.resolve(href: href, base: baseURL)
    }

    static func links(from json: Any?, normalizeHREF: (String) -> String = { $0 }) throws -> [Link] {
        guard let array = json as? [[String: Any]] else {
            return []
        }
        return try array.map { try Link(json: $0, normalizeHREF: normalizeHREF) }
    }
}

public extension Array where Element == Link {
    func first(withRel rel: LinkRelation) -> Link? {
        first { $0.rels.contains(rel) }
    }
}

public struct LinkRelation: Hashable, ExpressibleByStringLiteral {
    public let string: String

    public init(_ string: String) {
        self.string = string.lowercased()
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public func hasPrefix(_ prefix: String) -> Bool {
        string.hasPrefix(prefix.lowercased())
    }

    public var isSample: Bool {
        self == .preview || self == .opdsAcquisitionSample
    }

    public var isImage: Bool {
        self == .opdsImage || hasPrefix(LinkRelation.opdsImage.string + "/")
    }

    public var isOPDSAcquisition: Bool {
        self == .opdsAcquisition || hasPrefix(LinkRelation.opdsAcquisition.string + "/")
    }

    public static let alternate = LinkRelation("alternate")
    public static let contents = LinkRelation("contents")
    public static let cover = LinkRelation("cover")
    public static let manifest = LinkRelation("manifest")
    public static let search = LinkRelation("search")
    public static let `self` = LinkRelation("self")
    public static let publication = LinkRelation("publication")
    public static let collection = LinkRelation("collection")
    public static let previous = LinkRelation("previous")
    public static let next = LinkRelation("next")
    public static let preview = LinkRelation("preview")
    public static let opdsAcquisition = LinkRelation("http://opds-spec.org/acquisition")
    public static let opdsAcquisitionOpenAccess = LinkRelation("http://opds-spec.org/acquisition/open-access")
    public static let opdsAcquisitionBorrow = LinkRelation("http://opds-spec.org/acquisition/borrow")
    public static let opdsAcquisitionBuy = LinkRelation("http://opds-spec.org/acquisition/buy")
    public static let opdsAcquisitionSample = LinkRelation("http://opds-spec.org/acquisition/sample")
    public static let opdsAcquisitionSubscribe = LinkRelation("http://opds-spec.org/acquisition/subscribe")
    public static let opdsImage = LinkRelation("http://opds-spec.org/image")
    public static let opdsImageThumbnail = LinkRelation("http://opds-spec.org/image/thumbnail")
    public static let opdsShelf = LinkRelation("http://opds-spec.org/shelf")
    public static let opdsSubscriptions = LinkRelation("http://opds-spec.org/subscriptions")
    public static let opdsFacet = LinkRelation("http://opds-spec.org/facet")
    public static let opdsFeatured = LinkRelation("http://opds-spec.org/featured")
    public static let opdsRecommended = LinkRelation("http://opds-spec.org/recommended")
    public static let opdsSortNew = LinkRelation("http://opds-spec.org/sort/new")
    public static let opdsSortPopular = LinkRelation("http://opds-spec.org/sort/popular")
    public static let opdsAuthenticate = LinkRelation("authenticate")
    public static let opdsRefresh = LinkRelation("refresh")
    public static let opdsLogo = LinkRelation("logo")
    public static let opdsRegister = LinkRelation("register")
    public static let opdsHelp = LinkRelation("help")

    static func array(from json: Any?) -> [LinkRelation] {
        if let relation = json as? String {
            return [LinkRelation(relation)]
        }
        if let relations = json as? [String] {
            return relations.map { LinkRelation($0) }
        }
        return []
    }
}

extension Array where Element == LinkRelation {
    func contains(_ relation: String) -> Bool {
        contains(LinkRelation(relation))
    }
}

enum OPDSLocalizedString {
    private static let languageTagShape = try! NSRegularExpression(
        pattern: #"\A(?:[a-z]{2,8}|[ix](?=-))(?:-[a-z0-9]{1,8})*\z"#
    )

    static func resolve(
        from json: Any?,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String? {
        if let string = json as? String { return string }
        guard let map = json as? [String: Any] else { return nil }

        var translations: [String: String] = [:]
        var ambiguousTags = Set<String>()
        for (key, rawValue) in map {
            let tag = normalizedTag(key)
            guard let value = rawValue as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ambiguousTags.contains(tag) == false,
                  languageTagShape.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil else {
                continue
            }
            if translations.updateValue(value, forKey: tag) != nil {
                translations.removeValue(forKey: tag)
                ambiguousTags.insert(tag)
            }
        }

        let tags = translations.keys.sorted()
        func regionalVariant(for range: String, preferredScript: Substring? = nil) -> String? {
            let match = tags.first { tag in
                guard tag.hasPrefix(range + "-") else { return false }
                guard let preferredScript, let script = explicitScript(in: tag) else { return true }
                return preferredScript == script
            }
            return match.flatMap { translations[$0] }
        }
        // Catalogs in Reader prefer Japanese, including Japanese regional variants.
        if let japanese = translations["ja"] ?? regionalVariant(for: "ja") { return japanese }
        let lookups = preferredLanguages.map { lookupRanges(for: $0) }
        for range in lookups.joined() {
            if let value = translations[range] { return value }
        }
        for ranges in lookups {
            let script = ranges.first.flatMap { explicitScript(in: $0) }
            for range in ranges {
                if let value = regionalVariant(for: range, preferredScript: script) { return value }
            }
        }
        return translations["en"] ?? regionalVariant(for: "en") ?? translations["und"]
            ?? tags.first.flatMap { translations[$0] }
    }

    private static func normalizedTag(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private static func explicitScript(in tag: String) -> Substring? {
        let prefix = tag.range(of: #"\A[a-z]{2,8}(?:-[a-z]{3}){0,3}-[a-z]{4}(?=-|\z)"#,
                               options: .regularExpression)
        return prefix.map { tag[$0].suffix(4) }
    }

    private static func lookupRanges(for language: String) -> [String] {
        var subtags = normalizedTag(language).split(separator: "-")
        var ranges: [String] = []
        while !subtags.isEmpty {
            ranges.append(subtags.joined(separator: "-"))
            subtags.removeLast()
            // A terminal singleton cannot introduce an extension on its own.
            while subtags.last?.count == 1 { subtags.removeLast() }
        }
        return ranges
    }
}

private extension String {
    static func array(from json: Any?) -> [String] {
        if let value = json as? String {
            return [value]
        }
        if let values = json as? [String] {
            return values
        }
        return []
    }
}

private extension Double {
    static func value(from json: Any?) -> Double? {
        switch json {
        case let value as Double:
            return value
        case let value as Int:
            return Double(value)
        case let value as NSNumber:
            return value.doubleValue
        default:
            return nil
        }
    }
}
