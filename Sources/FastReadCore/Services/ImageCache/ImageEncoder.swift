import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageEncoder {
    /// Encodes a `CGImage` to PNG, JPEG, or TIFF in sRGB color space.
    /// Preserves 16-bit depth for PNG and TIFF when the source image exceeds 8 bits per component.
    public static func encode(
        _ image: CGImage,
        format: ExportImageFormat,
        jpegQuality: Double = 0.92
    ) throws -> Data {
        let effectiveFormat: ExportImageFormat = (format == .original) ? .png : format
        guard let utType = effectiveFormat.utType else {
            throw DocumentError.exportFailed("Unsupported target export format")
        }

        let preserveBitDepth = effectiveFormat == .png || effectiveFormat == .tiff
        let srgbImage = convertToSRGBIfNeeded(image, preserveBitDepth: preserveBitDepth)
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

    private static func convertToSRGBIfNeeded(_ image: CGImage, preserveBitDepth: Bool) -> CGImage {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        if image.colorSpace?.name == CGColorSpace.sRGB {
            return image
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if preserveBitDepth && image.bitsPerComponent > 8 {
            #if _endian(little)
            let byteOrder16 = CGBitmapInfo.byteOrder16Little.rawValue
            #else
            let byteOrder16 = CGBitmapInfo.byteOrder16Big.rawValue
            #endif
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | byteOrder16
            )
            if let ctx16 = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: srgb,
                bitmapInfo: bitmapInfo.rawValue
            ) {
                ctx16.draw(image, in: rect)
                if let made = ctx16.makeImage() {
                    return made
                }
            }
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
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }
}
