import Foundation

public final class FolderAssetProvider: AssetProvider, @unchecked Sendable {
    public let rootURL: URL
    public let entries: [AssetEntry]

    private let fileURLs: [URL]
    private let indexByID: [String: Int]

    public init(folderURL: URL) throws {
        let canonicalRoot = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw DocumentError.fileNotFound(canonicalRoot.path)
        }

        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let fm = FileManager.default
        let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        var discovered: [(entry: AssetEntry, url: URL)] = []

        while let itemURL = enumerator?.nextObject() as? URL {
            let values = try itemURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                let resolvedTarget = itemURL.resolvingSymlinksInPath()
                if resolvedTarget.path != canonicalRoot.path && !resolvedTarget.path.hasPrefix(rootPrefix) {
                    throw DocumentError.symlinkRejected(itemURL.path)
                }
            }

            let resolvedFile = itemURL.standardizedFileURL.resolvingSymlinksInPath()
            if resolvedFile.path != canonicalRoot.path && !resolvedFile.path.hasPrefix(rootPrefix) {
                throw DocumentError.pathTraversalDetected(itemURL.path)
            }

            guard values.isRegularFile == true else { continue }
            let relative = String(resolvedFile.path.dropFirst(rootPrefix.count))
            guard !SupportedImageFormats.shouldIgnoreEntryPath(relative),
                  SupportedImageFormats.isImagePath(relative) else {
                continue
            }

            let size = UInt64(max(0, values.fileSize ?? 0))
            discovered.append((AssetEntry(relativePath: relative, byteSize: size), resolvedFile))
        }

        discovered.sort { NaturalSort.compare($0.entry.relativePath, $1.entry.relativePath) == .orderedAscending }
        guard !discovered.isEmpty else {
            throw DocumentError.corruptedDocument("No supported images found in folder '\(canonicalRoot.lastPathComponent)'")
        }

        self.rootURL = canonicalRoot
        self.entries = discovered.map(\.entry)
        self.fileURLs = discovered.map(\.url)
        var map: [String: Int] = [:]
        map.reserveCapacity(discovered.count)
        for (idx, item) in discovered.enumerated() {
            map[item.entry.relativePath] = idx
        }
        self.indexByID = map
    }

    public func readRawData(at index: Int) throws -> Data {
        guard fileURLs.indices.contains(index) else {
            throw DocumentError.missingResource("Page index \(index)")
        }
        return try Data(contentsOf: fileURLs[index], options: .mappedIfSafe)
    }

    public func readRawData(forAssetID assetID: String) throws -> Data {
        guard let idx = indexByID[assetID] else {
            throw DocumentError.missingResource(assetID)
        }
        return try readRawData(at: idx)
    }
}
