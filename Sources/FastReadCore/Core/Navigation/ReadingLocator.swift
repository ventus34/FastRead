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

    /// Tolerance-aware comparison so minor scroll/resize drift does not create duplicate bookmarks.
    public func isEquivalent(to other: ReadingLocator) -> Bool {
        switch (self, other) {
        case (.image(let a, _), .image(let b, _)):
            return a == b
        case (.pdf(let p1, _), .pdf(let p2, _)):
            return p1 == p2
        case (.epub(let h1, let a1, let o1, let pr1), .epub(let h2, let a2, let o2, let pr2)):
            guard h1 == h2 else { return false }
            if let o1, let o2 {
                return abs(o1 - o2) <= 80
            }
            if let pr1, let pr2 {
                return abs(pr1 - pr2) <= 0.03
            }
            return a1 == a2
        default:
            return false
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
    case webtoon

    public var displayName: String {
        switch self {
        case .singlePage: return "Single Page"
        case .doublePage: return "Double Page"
        case .continuous: return "Continuous"
        case .webtoon: return "Webtoon"
        }
    }

    public var isContinuousScroll: Bool {
        self == .continuous || self == .webtoon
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
