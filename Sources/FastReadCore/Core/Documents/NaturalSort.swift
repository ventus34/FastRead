import Foundation

public enum NaturalSort {
    /// Precomputed normalized sort key that avoids repeated Unicode normalization,
    /// path splitting, and lowercasing allocations during `O(N log N)` sorts.
    public struct SortKey: Comparable, Sendable {
        fileprivate struct Segment: Sendable {
            let normalized: String
            let scalars: [UnicodeScalar]
            let lowerNonASCII: [String?]

            init(_ raw: Substring) {
                let norm = String(raw).precomposedStringWithCanonicalMapping
                self.normalized = norm
                let list = Array(norm.unicodeScalars)
                self.scalars = list
                var lowered: [String?] = []
                if list.contains(where: { $0.value >= 128 }) {
                    lowered.reserveCapacity(list.count)
                    for scalar in list {
                        lowered.append(scalar.value >= 128 ? String(scalar).lowercased() : nil)
                    }
                }
                self.lowerNonASCII = lowered
            }
        }

        fileprivate let normalized: String
        fileprivate let segments: [Segment]

        public init(_ value: String) {
            self.normalized = value.precomposedStringWithCanonicalMapping
            self.segments = value.split(separator: "/", omittingEmptySubsequences: false).map(Segment.init)
        }

        public static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            compareKeys(lhs, rhs) == .orderedAscending
        }

        public static func == (lhs: SortKey, rhs: SortKey) -> Bool {
            compareKeys(lhs, rhs) == .orderedSame
        }
    }

    public static func sorted<T>(_ items: [T], by key: (T) -> String) -> [T] {
        items
            .map { (item: $0, key: SortKey(key($0))) }
            .sorted { $0.key < $1.key }
            .map(\.item)
    }

    /// Locale-independent natural comparison: compares path components segment by segment,
    /// treating numeric runs as integers (`1` < `2` < `10`) and text chunks case-insensitively.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        compareKeys(SortKey(lhs), SortKey(rhs))
    }

    public static func compareSegment(_ lhs: String, _ rhs: String) -> ComparisonResult {
        compareSegments(SortKey.Segment(lhs[...]), SortKey.Segment(rhs[...]))
    }

    private static func compareKeys(_ lhs: SortKey, _ rhs: SortKey) -> ComparisonResult {
        let count = min(lhs.segments.count, rhs.segments.count)
        for i in 0..<count {
            let res = compareSegments(lhs.segments[i], rhs.segments[i])
            if res != .orderedSame {
                return res
            }
        }
        if lhs.segments.count < rhs.segments.count { return .orderedAscending }
        if lhs.segments.count > rhs.segments.count { return .orderedDescending }
        return lhs.normalized.compare(rhs.normalized, options: .literal)
    }

    private static func compareSegments(_ lhs: SortKey.Segment, _ rhs: SortKey.Segment) -> ComparisonResult {
        let lScalars = lhs.scalars
        let rScalars = rhs.scalars
        var i = 0
        var j = 0

        while i < lScalars.count && j < rScalars.count {
            let lc = lScalars[i]
            let rc = rScalars[j]

            if isASCIIDigit(lc) && isASCIIDigit(rc) {
                let lStart = i
                while i < lScalars.count && isASCIIDigit(lScalars[i]) { i += 1 }
                let rStart = j
                while j < rScalars.count && isASCIIDigit(rScalars[j]) { j += 1 }

                var lTrimStart = lStart
                while lTrimStart < i && lScalars[lTrimStart].value == 48 { lTrimStart += 1 }
                var rTrimStart = rStart
                while rTrimStart < j && rScalars[rTrimStart].value == 48 { rTrimStart += 1 }

                let lTrimCount = i - lTrimStart
                let rTrimCount = j - rTrimStart
                if lTrimCount != rTrimCount {
                    return lTrimCount < rTrimCount ? .orderedAscending : .orderedDescending
                }
                for offset in 0..<lTrimCount {
                    let ld = lScalars[lTrimStart + offset]
                    let rd = rScalars[rTrimStart + offset]
                    if ld != rd {
                        return ld < rd ? .orderedAscending : .orderedDescending
                    }
                }
                // Equal numeric value; prefer shorter leading-zero padding
                let lLen = i - lStart
                let rLen = j - rStart
                if lLen != rLen {
                    return lLen < rLen ? .orderedAscending : .orderedDescending
                }
            } else {
                let lAscii = asciiLowercased(lc)
                let rAscii = asciiLowercased(rc)
                if let lAscii, let rAscii {
                    if lAscii != rAscii {
                        return lAscii < rAscii ? .orderedAscending : .orderedDescending
                    }
                } else {
                    let lLower = lhs.lowerNonASCII.isEmpty ? String(lc).lowercased() : (lhs.lowerNonASCII[i] ?? String(lc).lowercased())
                    let rLower = rhs.lowerNonASCII.isEmpty ? String(rc).lowercased() : (rhs.lowerNonASCII[j] ?? String(rc).lowercased())
                    if lLower != rLower {
                        return lLower < rLower ? .orderedAscending : .orderedDescending
                    }
                }
                i += 1
                j += 1
            }
        }

        if i < lScalars.count { return .orderedDescending }
        if j < rScalars.count { return .orderedAscending }
        return lhs.normalized.compare(rhs.normalized, options: .literal)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    private static func asciiLowercased(_ s: UnicodeScalar) -> UInt32? {
        guard s.value < 128 else { return nil }
        if s.value >= 65 && s.value <= 90 { return s.value + 32 }
        return s.value
    }
}
