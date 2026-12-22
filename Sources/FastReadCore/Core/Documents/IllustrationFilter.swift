import Foundation

public enum IllustrationFilter {
    public static func filter(
        _ items: [IllustrationItem],
        hideSmallOrnaments: Bool,
        hideDuplicates: Bool
    ) -> [IllustrationItem] {
        var seenHashes = Set<String>()
        var output: [IllustrationItem] = []

        for item in items {
            if hideSmallOrnaments && item.isSmallOrnament {
                continue
            }
            if hideDuplicates {
                if seenHashes.contains(item.sha256) {
                    continue
                }
                seenHashes.insert(item.sha256)
            }
            output.append(item)
        }
        return output
    }
}
