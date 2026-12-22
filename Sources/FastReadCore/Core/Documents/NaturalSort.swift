import Foundation

public enum NaturalSort {
    /// Locale-independent natural comparison: compares path components segment by segment,
    /// treating numeric runs as integers (`1` < `2` < `10`) and text chunks case-insensitively.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsParts = lhs.split(separator: "/", omittingEmptySubsequences: false)
        let rhsParts = rhs.split(separator: "/", omittingEmptySubsequences: false)
        let count = min(lhsParts.count, rhsParts.count)

        for i in 0..<count {
            let res = compareSegment(String(lhsParts[i]), String(rhsParts[i]))
            if res != .orderedSame {
                return res
            }
        }

        if lhsParts.count < rhsParts.count { return .orderedAscending }
        if lhsParts.count > rhsParts.count { return .orderedDescending }
        return lhs.precomposedStringWithCanonicalMapping.compare(
            rhs.precomposedStringWithCanonicalMapping,
            options: .literal
        )
    }

    public static func compareSegment(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsNorm = lhs.precomposedStringWithCanonicalMapping
        let rhsNorm = rhs.precomposedStringWithCanonicalMapping
        let lhsScalars = lhsNorm.unicodeScalars
        let rhsScalars = rhsNorm.unicodeScalars
        var i = lhsScalars.startIndex
        var j = rhsScalars.startIndex

        while i < lhsScalars.endIndex && j < rhsScalars.endIndex {
            let lc = lhsScalars[i]
            let rc = rhsScalars[j]

            if isASCIIDigit(lc) && isASCIIDigit(rc) {
                let lStart = i
                while i < lhsScalars.endIndex && isASCIIDigit(lhsScalars[i]) {
                    i = lhsScalars.index(after: i)
                }
                let rStart = j
                while j < rhsScalars.endIndex && isASCIIDigit(rhsScalars[j]) {
                    j = rhsScalars.index(after: j)
                }

                let lTrimmed = trimLeadingZeros(lhsScalars[lStart..<i])
                let rTrimmed = trimLeadingZeros(rhsScalars[rStart..<j])
                let lTrimCount = lhsScalars.distance(from: lTrimmed.startIndex, to: lTrimmed.endIndex)
                let rTrimCount = rhsScalars.distance(from: rTrimmed.startIndex, to: rTrimmed.endIndex)

                if lTrimCount != rTrimCount {
                    return lTrimCount < rTrimCount ? .orderedAscending : .orderedDescending
                }
                var li = lTrimmed.startIndex
                var ri = rTrimmed.startIndex
                while li < lTrimmed.endIndex {
                    if lTrimmed[li] != rTrimmed[ri] {
                        return lTrimmed[li] < rTrimmed[ri] ? .orderedAscending : .orderedDescending
                    }
                    li = lTrimmed.index(after: li)
                    ri = rTrimmed.index(after: ri)
                }
                // Equal numeric value; prefer shorter leading-zero padding
                let lLen = lhsScalars.distance(from: lStart, to: i)
                let rLen = rhsScalars.distance(from: rStart, to: j)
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
                    let lLower = String(lc).lowercased()
                    let rLower = String(rc).lowercased()
                    if lLower != rLower {
                        return lLower < rLower ? .orderedAscending : .orderedDescending
                    }
                }
                i = lhsScalars.index(after: i)
                j = rhsScalars.index(after: j)
            }
        }

        if i < lhsScalars.endIndex { return .orderedDescending }
        if j < rhsScalars.endIndex { return .orderedAscending }
        return lhsNorm.compare(rhsNorm, options: .literal)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    private static func asciiLowercased(_ s: UnicodeScalar) -> UInt32? {
        guard s.value < 128 else { return nil }
        if s.value >= 65 && s.value <= 90 { return s.value + 32 }
        return s.value
    }

    private static func trimLeadingZeros(_ slice: String.UnicodeScalarView.SubSequence) -> String.UnicodeScalarView.SubSequence {
        var idx = slice.startIndex
        while idx < slice.endIndex && slice[idx].value == 48 {
            idx = slice.index(after: idx)
        }
        return slice[idx..<slice.endIndex]
    }
}
