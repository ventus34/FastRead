import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ExportService {
    /// Verifies that the export destination will never overwrite the open source file or anything inside a source folder.
    public static func validateDestination(_ destinationURL: URL, sourceDocumentURL: URL?) throws {
        guard let sourceDocumentURL else { return }
        let dest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        let src = sourceDocumentURL.standardizedFileURL.resolvingSymlinksInPath()

        if dest.path == src.path {
            throw DocumentError.exportDestinationConflictsWithSource(dest.path)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue {
            let prefix = src.path.hasSuffix("/") ? src.path : src.path + "/"
            if dest.path.hasPrefix(prefix) {
                throw DocumentError.exportDestinationConflictsWithSource(dest.path)
            }
        }
    }

    /// Writes original resource bytes directly without decoding or recompression.
    public static func exportOriginalBytes(
        _ data: Data,
        to destinationURL: URL,
        sourceDocumentURL: URL? = nil
    ) throws {
        try validateDestination(destinationURL, sourceDocumentURL: sourceDocumentURL)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destinationURL, options: .atomic)
    }

    /// Encodes a `CGImage` to PNG, JPEG, or TIFF in sRGB color space.
    public static func encodeImage(
        _ image: CGImage,
        format: ExportImageFormat,
        jpegQuality: Double = 0.92
    ) throws -> Data {
        let effectiveFormat: ExportImageFormat = (format == .original) ? .png : format
        guard let utType = effectiveFormat.utType else {
            throw DocumentError.exportFailed("Unsupported target export format")
        }

        let srgbImage = convertToSRGBIfNeeded(image)
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType.identifier as CFString, 1, nil) else {
            throw DocumentError.exportFailed("Unable to create image destination for \(effectiveFormat.displayName)")
        }

        var properties: [CFString: Any] = [:]
        if effectiveFormat == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = min(1.0, max(0.05, jpegQuality))
        }

        CGImageDestinationAddImage(dest, srgbImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw DocumentError.exportFailed("Failed to encode \(effectiveFormat.displayName) image")
        }

        return mutableData as Data
    }

    public static func exportRenderedImage(
        _ image: CGImage,
        format: ExportImageFormat,
        jpegQuality: Double = 0.92,
        to destinationURL: URL,
        sourceDocumentURL: URL? = nil
    ) throws {
        try validateDestination(destinationURL, sourceDocumentURL: sourceDocumentURL)
        let encoded = try encodeImage(image, format: format, jpegQuality: jpegQuality)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoded.write(to: destinationURL, options: .atomic)
    }

    public static func exportSpread(
        left: CGImage,
        right: CGImage,
        options: SpreadCompositionOptions,
        format: ExportImageFormat,
        jpegQuality: Double = 0.92,
        to destinationURL: URL,
        sourceDocumentURL: URL? = nil
    ) throws -> CGImage {
        try validateDestination(destinationURL, sourceDocumentURL: sourceDocumentURL)
        let composited = try SpreadCompositor.composite(left: left, right: right, options: options)
        let encoded = try encodeImage(composited, format: format, jpegQuality: jpegQuality)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoded.write(to: destinationURL, options: .atomic)
        return composited
    }

    public static func batchExport(
        itemCount: Int,
        destinationDirectory: URL,
        sourceDocumentURL: URL? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil,
        itemHandler: @Sendable (Int, URL) async throws -> URL
    ) async throws -> [URL] {
        try validateDestination(destinationDirectory, sourceDocumentURL: sourceDocumentURL)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        var exportedURLs: [URL] = []
        exportedURLs.reserveCapacity(itemCount)

        for idx in 0..<itemCount {
            try Task.checkCancellation()
            let writtenURL = try await itemHandler(idx, destinationDirectory)
            exportedURLs.append(writtenURL)
            progress?(idx + 1, itemCount)
        }

        return exportedURLs
    }

    private static func convertToSRGBIfNeeded(_ image: CGImage) -> CGImage {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        if image.colorSpace?.name == CGColorSpace.sRGB {
            return image
        }
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }
}
