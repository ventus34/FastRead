import Foundation

public final class FolderAssetProvider: AssetProvider, @unchecked Sendable {
    public struct ScannedImage: Sendable {
        public let entry: AssetEntry
        public let url: URL
        public let modificationTimestamp: TimeInterval
    }

    public let rootURL: URL
    public let entries: [AssetEntry]
    public let comicInfo: ComicInfo?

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
        var seenResolvedPaths = Set<String>()

        while let itemURL = enumerator?.nextObject() as? URL {
            guard let values = try? itemURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .contentModificationDateKey
            ]) else {
                continue
            }
            let resolvedFile = itemURL.standardizedFileURL.resolvingSymlinksInPath()
            let isImageCandidate = SupportedImageFormats.isImagePath(itemURL.path)
                || SupportedImageFormats.isImagePath(resolvedFile.path)

            if values.isSymbolicLink == true {
                if resolvedFile.path != canonicalRoot.path && !resolvedFile.path.hasPrefix(rootPrefix) {
                    if isImageCandidate {
                        throw DocumentError.symlinkRejected(itemURL.path)
                    }
                    continue
                }
            }

            if resolvedFile.path != canonicalRoot.path && !resolvedFile.path.hasPrefix(rootPrefix) {
                if isImageCandidate {
                    throw DocumentError.pathTraversalDetected(itemURL.path)
                }
                continue
            }

            guard values.isRegularFile == true else { continue }
            let relative = String(resolvedFile.path.dropFirst(rootPrefix.count))
            guard !SupportedImageFormats.shouldIgnoreEntryPath(relative),
                  SupportedImageFormats.isImagePath(relative) else {
                continue
            }

            guard seenResolvedPaths.insert(resolvedFile.path).inserted else {
                continue
            }

            let resolvedValues = try? resolvedFile.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = UInt64(max(0, resolvedValues?.fileSize ?? values.fileSize ?? 0))
            let mtime = (resolvedValues?.contentModificationDate ?? values.contentModificationDate)?.timeIntervalSince1970 ?? 0
            discovered.append(
                ScannedImage(
                    entry: AssetEntry(relativePath: relative, byteSize: size),
                    url: resolvedFile,
                    modificationTimestamp: mtime
                )
            )
        }

        return NaturalSort.sorted(discovered, by: { $0.entry.relativePath })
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

        if let comicURL = Self.findComicInfoURL(in: canonicalRoot),
           let comicData = try? Data(contentsOf: comicURL) {
            self.comicInfo = ComicInfo.parse(data: comicData)
        } else {
            self.comicInfo = nil
        }
    }

    public func fileURL(at index: Int) -> URL? {
        guard fileURLs.indices.contains(index) else { return nil }
        return fileURLs[index]
    }

    public func readRawData(at index: Int) throws -> Data {
        guard fileURLs.indices.contains(index) else {
            throw DocumentError.missingResource("Page index \(index)")
        }
        return try Data(contentsOf: fileURLs[index])
    }

    public func readRawData(forAssetID assetID: String) throws -> Data {
        guard let idx = indexByID[assetID] else {
            throw DocumentError.missingResource(assetID)
        }
        return try readRawData(at: idx)
    }

    private static func findComicInfoURL(in root: URL) -> URL? {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return nil }

        func isValidComicInfo(_ item: URL) -> Bool {
            guard item.lastPathComponent.lowercased() == "comicinfo.xml",
                  let vals = try? item.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true,
                  (vals.fileSize ?? 0) <= 2 * 1024 * 1024 else { return false }
            return true
        }

        if let rootMatch = children.first(where: isValidComicInfo) {
            return rootMatch
        }

        // Also check one subdirectory level deep to match CBZ/CBR/CB7 archives.
        for child in children {
            guard let vals = try? child.resourceValues(forKeys: Set(keys)),
                  vals.isDirectory == true,
                  vals.isSymbolicLink != true,
                  let subChildren = try? fm.contentsOfDirectory(
                      at: child,
                      includingPropertiesForKeys: keys,
                      options: [.skipsHiddenFiles]
                  ),
                  let subMatch = subChildren.first(where: isValidComicInfo) else { continue }
            return subMatch
        }
        return nil
    }
}
