import Foundation

public enum PageSpread: Sendable, Equatable, Hashable, Identifiable {
    case single(Int)
    case pair(first: Int, second: Int)

    public var id: String {
        switch self {
        case .single(let idx): return "s-\(idx)"
        case .pair(let a, let b): return "p-\(a)-\(b)"
        }
    }

    public var logicalIndices: [Int] {
        switch self {
        case .single(let idx): return [idx]
        case .pair(let first, let second): return [first, second]
        }
    }

    public var primaryIndex: Int {
        switch self {
        case .single(let idx): return idx
        case .pair(let first, _): return first
        }
    }

    public func contains(_ pageIndex: Int) -> Bool {
        switch self {
        case .single(let idx): return idx == pageIndex
        case .pair(let first, let second): return first == pageIndex || second == pageIndex
        }
    }

    /// Physical left-to-right display order for UI and export composition.
    /// In RTL, logical page `second` is placed on the left and `first` on the right.
    public func visualIndices(direction: ReadingDirection) -> [Int] {
        switch self {
        case .single(let idx):
            return [idx]
        case .pair(let first, let second):
            switch direction {
            case .leftToRight: return [first, second]
            case .rightToLeft: return [second, first]
            }
        }
    }

    public func displayRangeLabel(totalPages: Int) -> String {
        switch self {
        case .single(let idx):
            return "\(idx + 1) / \(totalPages)"
        case .pair(let first, let second):
            return "\(first + 1)–\(second + 1) / \(totalPages)"
        }
    }
}

public enum SpreadPlanner {
    /// Plans presentation spreads from `0..<pageCount`.
    /// Invariants:
    /// - Every page index `0..<pageCount` appears exactly once across all returned spreads.
    /// - Wide pages are never merged with another page.
    /// - `pairingShift` always shifts pairing by 1 page regardless of `coverIsStandalone`.
    public static func plan(
        pageCount: Int,
        layout: ReadingLayout,
        coverIsStandalone: Bool,
        pairingShift: Bool,
        widePageIndices: Set<Int>
    ) -> [PageSpread] {
        guard pageCount > 0 else { return [] }

        if layout != .doublePage {
            return (0..<pageCount).map { .single($0) }
        }

        var spreads: [PageSpread] = []
        var index = 0

        // When coverIsStandalone != pairingShift, page 0 stands alone, shifting subsequent pairs.
        let firstStandsAlone = (coverIsStandalone != pairingShift)
        if firstStandsAlone {
            spreads.append(.single(0))
            index = 1
        }

        while index < pageCount {
            if widePageIndices.contains(index) {
                spreads.append(.single(index))
                index += 1
                continue
            }

            let nextIndex = index + 1
            if nextIndex >= pageCount || widePageIndices.contains(nextIndex) {
                spreads.append(.single(index))
                index += 1
            } else {
                spreads.append(.pair(first: index, second: nextIndex))
                index += 2
            }
        }

        return spreads
    }

    public static func spreadIndex(containingPage pageIndex: Int, in spreads: [PageSpread]) -> Int {
        if let found = spreads.firstIndex(where: { $0.contains(pageIndex) }) {
            return found
        }
        return max(0, min(spreads.count - 1, pageIndex))
    }
}
