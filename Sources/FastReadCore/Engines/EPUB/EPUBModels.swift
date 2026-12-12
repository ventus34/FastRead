import Foundation

public enum EPUBResourceURL {
    public static let scheme = "fastread"

    public static func make(archivePath: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "book"
        components.path = "/" + archivePath
        return components.url
    }

    public static func resolve(_ url: URL) -> (archivePath: String, fragment: String?)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == scheme, components.host == "book",
              components.path.hasPrefix("/"), components.path.count > 1 else { return nil }
        return (String(components.path.dropFirst()), components.fragment)
    }
}

public struct EPUBSearchMatch: Encodable, Sendable, Equatable {
    public let text: String
    public let occurrence: Int

    public init(text: String, occurrence: Int) {
        self.text = text
        self.occurrence = occurrence
    }
}

public enum EPUBFontObfuscation: String, Codable, Sendable, Equatable {
    case idpf
    case adobe
}

public enum EPUBLayoutMode: String, Codable, Sendable {
    case reflowable
    case prePaginated
}

public enum EPUBSpreadPreference: String, Codable, Sendable {
    case auto
    case none
    case landscape
    case both
}

public enum EPUBPageSpreadHint: String, Codable, Sendable {
    case unspecified
    case left
    case right
    case center
}

public struct EPUBManifestItem: Sendable, Equatable {
    public let id: String
    public let href: String          // Archive-relative normalized path
    public let originalHref: String  // OPF-relative raw href
    public let mediaType: String
    public let properties: Set<String>

    public init(id: String, href: String, originalHref: String, mediaType: String, properties: Set<String>) {
        self.id = id
        self.href = href
        self.originalHref = originalHref
        self.mediaType = mediaType
        self.properties = properties
    }
}

public struct EPUBSpineItem: Sendable, Equatable {
    public let index: Int
    public let idref: String
    public let href: String
    public let mediaType: String
    public let linear: Bool
    public let layoutMode: EPUBLayoutMode
    public let spreadHint: EPUBPageSpreadHint
    /// Non-nil when a fixed-layout spine item is a pure single-image page (no visible text or overlays),
    /// enabling lossless Export Original without recompression.
    public let directImageAssetPath: String?

    public init(
        index: Int,
        idref: String,
        href: String,
        mediaType: String,
        linear: Bool,
        layoutMode: EPUBLayoutMode,
        spreadHint: EPUBPageSpreadHint,
        directImageAssetPath: String?
    ) {
        self.index = index
        self.idref = idref
        self.href = href
        self.mediaType = mediaType
        self.linear = linear
        self.layoutMode = layoutMode
        self.spreadHint = spreadHint
        self.directImageAssetPath = directImageAssetPath
    }
}

public struct EPUBPackage: Sendable, Equatable {
    public let opfPath: String
    public let title: String
    public let author: String?
    public let language: String?
    public let uniqueIdentifier: String?
    public let epubVersion: String?
    public let direction: ReadingDirection
    public let defaultLayout: EPUBLayoutMode
    public let isFixedLayout: Bool
    public let coverHref: String?
    public let manifestByID: [String: EPUBManifestItem]
    public let manifestByHref: [String: EPUBManifestItem]
    public let spine: [EPUBSpineItem]
    public let toc: [TOCItem]
    public let obfuscatedResources: [String: EPUBFontObfuscation]
}
