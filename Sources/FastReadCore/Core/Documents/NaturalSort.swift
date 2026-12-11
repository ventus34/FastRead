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
        return lhs.precomposedStringWithCanonicalMapping.compare(rhs.precomposedStringWithCanonicalMapping)
    }

    public static func compareSegment(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsNorm = lhs.precomposedStringWithCanonicalMapping
        let rhsNorm = rhs.precomposedStringWithCanonicalMapping
        let lhsScalars = Array(lhsNorm.unicodeScalars)
        let rhsScalars = Array(rhsNorm.unicodeScalars)
        var i = 0
        var j = 0

        while i < lhsScalars.count && j < rhsScalars.count {
            let lc = lhsScalars[i]
            let rc = rhsScalars[j]

            if isASCIIDigit(lc) && isASCIIDigit(rc) {
                let lStart = i
                while i < lhsScalars.count && isASCIIDigit(lhsScalars[i]) { i += 1 }
                let rStart = j
                while j < rhsScalars.count && isASCIIDigit(rhsScalars[j]) { j += 1 }

                let lTrimmed = trimLeadingZeros(lhsScalars[lStart..<i])
                let rTrimmed = trimLeadingZeros(rhsScalars[rStart..<j])

                if lTrimmed.count != rTrimmed.count {
                    return lTrimmed.count < rTrimmed.count ? .orderedAscending : .orderedDescending
                }
                for k in 0..<lTrimmed.count {
                    if lTrimmed[lTrimmed.startIndex + k] != rTrimmed[rTrimmed.startIndex + k] {
                        return lTrimmed[lTrimmed.startIndex + k] < rTrimmed[rTrimmed.startIndex + k] ? .orderedAscending : .orderedDescending
                    }
                }
                // Equal numeric value; prefer shorter leading-zero padding
                let lLen = i - lStart
                let rLen = j - rStart
                if lLen != rLen {
                    return lLen < rLen ? .orderedAscending : .orderedDescending
                }
            } else {
                let lLower = String(lc).lowercased()
                let rLower = String(rc).lowercased()
                if lLower != rLower {
                    return lLower < rLower ? .orderedAscending : .orderedDescending
                }
                i += 1
                j += 1
            }
        }

        if i < lhsScalars.count { return .orderedDescending }
        if j < rhsScalars.count { return .orderedAscending }
        return lhsNorm.compare(rhsNorm)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    private static func trimLeadingZeros(_ slice: ArraySlice<UnicodeScalar>) -> ArraySlice<UnicodeScalar> {
        var idx = slice.startIndex
        while idx < slice.endIndex && slice[idx].value == 48 {
            idx = slice.index(after: idx)
        }
        return slice[idx..<slice.endIndex]
    }
}
