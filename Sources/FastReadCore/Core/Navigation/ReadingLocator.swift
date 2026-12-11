import Foundation

public enum ReadingLocator: Codable, Sendable, Equatable, Hashable {
    case image(assetID: String, fallbackIndex: Int)
    case pdf(pageIndex: Int, verticalFraction: Double?)
    case epub(resourceHref: String, anchor: String?, textOffset: Int?, progression: Double?)

    public var pageIndex: Int? {
        switch self {
        case .image(_, let idx): return idx
        case .pdf(let idx, _): return idx
        case .epub: return nil
        }
    }
}

public enum ReadingDirection: String, Codable, Sendable, CaseIterable {
    case leftToRight
    case rightToLeft

    public var displayName: String {
        switch self {
        case .leftToRight: return "LTR"
        case .rightToLeft: return "RTL"
        }
    }

    public var toggled: ReadingDirection {
        self == .leftToRight ? .rightToLeft : .leftToRight
    }
}

public enum ReadingLayout: String, Codable, Sendable, CaseIterable {
    case singlePage
    case doublePage
    case continuous

    public var displayName: String {
        switch self {
        case .singlePage: return "Single Page"
        case .doublePage: return "Double Page"
        case .continuous: return "Continuous"
        }
    }
}

public enum ZoomMode: Codable, Sendable, Equatable, Hashable {
    case fitPage
    case fitWidth
    case fitHeight
    case originalSize
    case custom(Double)

    public var displayName: String {
        switch self {
        case .fitPage: return "Fit Page"
        case .fitWidth: return "Fit Width"
        case .fitHeight: return "Fit Height"
        case .originalSize: return "Original Size (100%)"
        case .custom(let factor): return "\(Int((factor * 100).rounded()))%"
        }
    }

    public var numericFactor: Double? {
        switch self {
        case .originalSize: return 1.0
        case .custom(let factor): return factor
        case .fitPage, .fitWidth, .fitHeight: return nil
        }
    }
}
