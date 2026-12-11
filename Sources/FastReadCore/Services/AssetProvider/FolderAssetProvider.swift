import Foundation

public final class FolderAssetProvider: AssetProvider, @unchecked Sendable {
    public struct ScannedImage: Sendable {
        public let entry: AssetEntry
        public let url: URL
        public let modificationTimestamp: TimeInterval
    }

    public let rootURL: URL
    public let entries: [AssetEntry]

    private let fileURLs: [URL]
    private let indexByID: [String: Int]

    public static func scanImages(in folderURL: URL) throws -> [ScannedImage] {
        let canonicalRoot = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw DocumentError.fileNotFound(canonicalRoot.path)
        }

        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let fm = FileManager.default
        let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        var discovered: [ScannedImage] = []

        while let itemURL = enumerator?.nextObject() as? URL {
            let values = try itemURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .contentModificationDateKey
            ])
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
            let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            discovered.append(
                ScannedImage(
                    entry: AssetEntry(relativePath: relative, byteSize: size),
                    url: resolvedFile,
                    modificationTimestamp: mtime
                )
            )
        }

        discovered.sort { NaturalSort.compare($0.entry.relativePath, $1.entry.relativePath) == .orderedAscending }
        return discovered
    }

    public init(folderURL: URL, preScanned: [ScannedImage]? = nil) throws {
        let canonicalRoot = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        let discovered = try preScanned ?? Self.scanImages(in: canonicalRoot)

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
