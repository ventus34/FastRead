import Foundation

public final class CBZAssetProvider: AssetProvider, @unchecked Sendable {
    public let rootURL: URL
    public let entries: [AssetEntry]

    private let archive: ZIPArchive
    private let zipEntries: [ZIPEntry]
    private let indexByID: [String: Int]

    public init(cbzURL: URL, limits: ZIPSecurityLimits = .default) throws {
        let archive = try ZIPArchive(url: cbzURL, limits: limits)
        var imageZipEntries = archive.entries.filter { entry in
            !entry.isDirectory
                && !SupportedImageFormats.shouldIgnoreEntryPath(entry.path)
                && SupportedImageFormats.isImagePath(entry.path)
        }
        imageZipEntries.sort { NaturalSort.compare($0.path, $1.path) == .orderedAscending }

        guard !imageZipEntries.isEmpty else {
            throw DocumentError.corruptedArchive("No supported images found in CBZ '\(cbzURL.lastPathComponent)'")
        }

        self.archive = archive
        self.rootURL = archive.url
        self.zipEntries = imageZipEntries
        self.entries = imageZipEntries.map { AssetEntry(relativePath: $0.path, byteSize: $0.uncompressedSize) }
        var map: [String: Int] = [:]
        map.reserveCapacity(imageZipEntries.count)
        for (idx, item) in imageZipEntries.enumerated() {
            map[item.path] = idx
        }
        self.indexByID = map
    }

    public func readRawData(at index: Int) throws -> Data {
        guard zipEntries.indices.contains(index) else {
            throw DocumentError.missingResource("Page index \(index)")
        }
        return try archive.readEntryData(zipEntries[index])
    }

    public func readRawData(forAssetID assetID: String) throws -> Data {
        guard let idx = indexByID[assetID] else {
            throw DocumentError.missingResource(assetID)
        }
        return try readRawData(at: idx)
    }
}
