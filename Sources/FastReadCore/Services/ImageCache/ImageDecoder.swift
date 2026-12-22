import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct PixelDimensions: Sendable, Equatable, Codable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var aspectRatio: Double {
        guard height > 0 else { return 1.0 }
        return Double(width) / Double(height)
    }

    public var isWideSpread: Bool {
        width > 0 && height > 0 && aspectRatio >= 1.2
    }
}

public struct ImageTechnicalInfo: Sendable, Equatable {
    public let dimensions: PixelDimensions
    public let colorSpaceName: String?
    public let codecName: String?
    public let bitsPerPixel: Int?

    public init(
        dimensions: PixelDimensions,
        colorSpaceName: String?,
        codecName: String?,
        bitsPerPixel: Int?
    ) {
        self.dimensions = dimensions
        self.colorSpaceName = colorSpaceName
        self.codecName = codecName
        self.bitsPerPixel = bitsPerPixel
    }
}

public enum ImageDecoder {
    public static let maxPixelDimension = 32_768
    public static let maxTotalPixels = 250_000_000

    /// Reads oriented pixel dimensions directly from file URL header without mapping or decoding pixels.
    public static func readImageSize(url: URL) throws -> PixelDimensions {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw DocumentError.invalidImage("Unable to open image header at \(url.lastPathComponent)")
        }
        return try readImageSize(from: source)
    }

    /// Reads oriented pixel dimensions from image header without decoding full pixel buffer.
    public static func readImageSize(data: Data) throws -> PixelDimensions {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw DocumentError.invalidImage("Unable to inspect image dimensions")
        }
        return try readImageSize(from: source)
    }

    public static func inspectImageInfo(data: Data) -> ImageTechnicalInfo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return inspectImageInfo(from: source)
    }

    public static func inspectImageInfo(url: URL) -> ImageTechnicalInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return inspectImageInfo(from: source)
    }

    private static func inspectImageInfo(from source: CGImageSource) -> ImageTechnicalInfo? {
        guard let dims = try? readImageSize(from: source),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let colorModel = props[kCGImagePropertyColorModel] as? String
        let profile = props[kCGImagePropertyProfileName] as? String
        let colorSpace: String?
        if let profile, let colorModel {
            colorSpace = "\(colorModel) (\(profile))"
        } else {
            colorSpace = profile ?? colorModel
        }
        let depth = props[kCGImagePropertyDepth] as? Int
        let rawUTI = CGImageSourceGetType(source) as String?
        let codecName: String?
        if let rawUTI, let ut = UTType(rawUTI) {
            codecName = ut.localizedDescription ?? ut.preferredFilenameExtension?.uppercased() ?? rawUTI
        } else {
            codecName = rawUTI
        }
        return ImageTechnicalInfo(
            dimensions: dims,
            colorSpaceName: colorSpace,
            codecName: codecName,
            bitsPerPixel: depth
        )
    }

    private static func readImageSize(from source: CGImageSource) throws -> PixelDimensions {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0 else {
            throw DocumentError.invalidImage("Unable to inspect image dimensions")
        }

        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapped = orientation >= 5 && orientation <= 8
        let w = swapped ? rawH : rawW
        let h = swapped ? rawW : rawH
        try validateDimensions(width: w, height: h)
        return PixelDimensions(width: w, height: h)
    }

    public static func decodeImage(data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0 else {
            throw DocumentError.invalidImage("Unable to inspect image dimensions")
        }

        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapped = orientation >= 5 && orientation <= 8
        let width = swapped ? rawH : rawW
        let height = swapped ? rawW : rawH
        try validateDimensions(width: width, height: height)

        if orientation == 1,
           let directImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            return directImage
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ]

        if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return oriented
        }

        guard let rawImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw DocumentError.invalidImage("Unable to decode image pixels")
        }
        return rawImage
    }

    /// Decodes a thumbnail directly at `maxPixelSize` without retaining the full-resolution bitmap.
    public static func decodeThumbnail(data: Data, maxPixelSize: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw DocumentError.invalidImage("Unable to create image source for thumbnail")
        }
        _ = try readImageSize(from: source)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw DocumentError.invalidImage("Unable to generate thumbnail")
        }
        return thumb
    }

    /// Computes a normalized [0,1] content crop rectangle trimming near-white borders for non-destructive preview.
    public static func detectWhiteMarginCropRect(for image: CGImage, luminanceThreshold: UInt8 = 242) -> CGRect {
        let sampleW = min(256, max(16, image.width))
        let sampleH = min(256, max(16, image.height))
        let bytesPerRow = sampleW * 4
        var buffer = [UInt8](repeating: 255, count: sampleW * sampleH * 4)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &buffer,
                width: sampleW,
                height: sampleH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var minX = sampleW
        var maxX = -1
        var minY = sampleH
        var maxY = -1

        for y in 0..<sampleH {
            for x in 0..<sampleW {
                let offset = (y * sampleW + x) * 4
                let r = buffer[offset]
                let g = buffer[offset + 1]
                let b = buffer[offset + 2]
                let lum = (Int(r) * 299 + Int(g) * 587 + Int(b) * 114) / 1000
                if lum < Int(luminanceThreshold) {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX > minX, maxY > minY else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        // Small 1-sample safety pad
        let padX = max(0, minX - 1)
        let padY = max(0, minY - 1)
        let padMaxX = min(sampleW - 1, maxX + 1)
        let padMaxY = min(sampleH - 1, maxY + 1)

        return CGRect(
            x: Double(padX) / Double(sampleW),
            y: Double(padY) / Double(sampleH),
            width: Double(padMaxX - padX + 1) / Double(sampleW),
            height: Double(padMaxY - padY + 1) / Double(sampleH)
        )
    }

    public static func validateDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0 else {
            throw DocumentError.invalidImage("Image has non-positive dimensions")
        }
        guard width <= maxPixelDimension, height <= maxPixelDimension else {
            throw DocumentError.resourceLimitExceeded("Image dimension \(width)x\(height) exceeds limit \(maxPixelDimension)")
        }
        let total = Int64(width) * Int64(height)
        guard total <= Int64(maxTotalPixels) else {
            throw DocumentError.resourceLimitExceeded("Image pixel count \(total) exceeds limit \(maxTotalPixels)")
        }
    }
}
