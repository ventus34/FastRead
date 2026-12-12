import Foundation

public enum PageRangeParser {
    /// Parses 1-based page range strings like `"1-5, 8, 12-15"` into sorted, unique 0-based indices.
    public static func parse(_ input: String, totalPages: Int) throws -> [Int] {
        guard totalPages > 0 else {
            throw DocumentError.exportFailed("Document has no pages.")
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DocumentError.exportFailed("Enter a page range such as 1-5, 8.")
        }

        var indices = Set<Int>()
        let tokens = trimmed.split(separator: ",", omittingEmptySubsequences: false)

        for rawToken in tokens {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw DocumentError.exportFailed("Invalid empty range segment in '\(input)'.")
            }

            if token.contains("-") {
                let bounds = token.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let startOne = Int(bounds[0].trimmingCharacters(in: .whitespaces)),
                      let endOne = Int(bounds[1].trimmingCharacters(in: .whitespaces)),
                      startOne >= 1,
                      endOne >= startOne,
                      endOne <= totalPages else {
                    throw DocumentError.exportFailed("Invalid page range '\(token)' (valid: 1–\(totalPages)).")
                }
                for oneBased in startOne...endOne {
                    indices.insert(oneBased - 1)
                }
            } else {
                guard let oneBased = Int(token), oneBased >= 1, oneBased <= totalPages else {
                    throw DocumentError.exportFailed("Page '\(token)' is out of bounds (valid: 1–\(totalPages)).")
                }
                indices.insert(oneBased - 1)
            }
        }

        return indices.sorted()
    }

    /// Formats 0-based page indices into a compact 1-based range string (e.g. `[0, 1, 2, 4]` -> `"1-3, 5"`).
    public static func format(_ zeroBasedIndices: [Int]) -> String {
        let sorted = Array(Set(zeroBasedIndices)).sorted()
        guard !sorted.isEmpty else { return "" }

        var parts: [String] = []
        var rangeStart = sorted[0]
        var prev = sorted[0]

        for idx in sorted.dropFirst() {
            if idx == prev + 1 {
                prev = idx
            } else {
                parts.append(rangeStart == prev ? "\(rangeStart + 1)" : "\(rangeStart + 1)-\(prev + 1)")
                rangeStart = idx
                prev = idx
            }
        }
        parts.append(rangeStart == prev ? "\(rangeStart + 1)" : "\(rangeStart + 1)-\(prev + 1)")
        return parts.joined(separator: ", ")
    }
}
