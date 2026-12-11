import Foundation

public enum SupportedImageFormats {
    public static let extensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "tif", "tiff", "bmp", "avif"
    ]

    public static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return extensions.contains(ext)
    }

    public static func shouldIgnoreEntryPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        for part in parts {
            if part == "__MACOSX" || part.hasPrefix(".") {
                return true
            }
        }
        return false
    }
}

public struct AssetEntry: Sendable, Equatable, Identifiable {
    public var id: String { relativePath }
    public let relativePath: String
    public let filename: String
    public let fileExtension: String
    public let byteSize: UInt64

    public init(relativePath: String, byteSize: UInt64) {
        self.relativePath = relativePath
        self.filename = (relativePath as NSString).lastPathComponent
        self.fileExtension = (relativePath as NSString).pathExtension.lowercased()
        self.byteSize = byteSize
    }
}

public protocol AssetProvider: Sendable {
    var rootURL: URL { get }
    var entries: [AssetEntry] { get }
    func readRawData(at index: Int) throws -> Data
    func readRawData(forAssetID assetID: String) throws -> Data
}
