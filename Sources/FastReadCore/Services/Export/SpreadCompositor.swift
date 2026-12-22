import CoreGraphics
import Foundation

public enum SpreadCompositor {
    public struct ComputedLayout: Sendable, Equatable {
        public let leftDrawSize: CGSize
        public let rightDrawSize: CGSize
        public let canvasWidth: Int
        public let canvasHeight: Int
        public let leftOrigin: CGPoint
        public let rightOrigin: CGPoint
    }

    public static func crop(_ image: CGImage, insets: EdgeInsetsPx) throws -> CGImage {
        if insets == .zero {
            return image
        }
        guard insets.left >= 0, insets.right >= 0, insets.top >= 0, insets.bottom >= 0,
              insets.left < image.width, insets.right < image.width - insets.left,
              insets.top < image.height, insets.bottom < image.height - insets.top else {
            throw DocumentError.exportFailed("Crop insets exceed image dimensions (\(image.width)x\(image.height))")
        }
        let newW = image.width - insets.left - insets.right
        let newH = image.height - insets.top - insets.bottom
        // CGImage.cropping uses top-left origin in pixel coordinates
        let rect = CGRect(x: insets.left, y: insets.top, width: newW, height: newH)
        guard let cropped = image.cropping(to: rect) else {
            throw DocumentError.exportFailed("Unable to crop image to \(rect)")
        }
        return cropped
    }

    public static func computeLayout(
        leftSize: CGSize,
        rightSize: CGSize,
        options: SpreadCompositionOptions
    ) -> ComputedLayout {
        var lw = max(1.0, leftSize.width)
        var lh = max(1.0, leftSize.height)
        var rw = max(1.0, rightSize.width)
        var rh = max(1.0, rightSize.height)

        switch options.scalingMode {
        case .preserveSourceResolution:
            break
        case .matchMaxHeight:
            let targetH = max(lh, rh)
            if lh != targetH {
                let scale = targetH / lh
                lw = (lw * scale).rounded()
                lh = targetH
            }
            if rh != targetH {
                let scale = targetH / rh
                rw = (rw * scale).rounded()
                rh = targetH
            }
        case .matchMinHeight:
            let targetH = min(lh, rh)
            if lh != targetH {
                let scale = targetH / lh
                lw = max(1, (lw * scale).rounded())
                lh = targetH
            }
            if rh != targetH {
                let scale = targetH / rh
                rw = max(1, (rw * scale).rounded())
                rh = targetH
            }
        }

        let maxIntCG = CGFloat(Int.max / 4)
        let safeLW = lw.isFinite ? min(maxIntCG, max(1.0, lw)) : 1.0
        let safeLH = lh.isFinite ? min(maxIntCG, max(1.0, lh)) : 1.0
        let safeRW = rw.isFinite ? min(maxIntCG, max(1.0, rw)) : 1.0
        let safeRH = rh.isFinite ? min(maxIntCG, max(1.0, rh)) : 1.0
        let safeGutter = max(0, min(Int.max / 4, options.gutterPixels))

        let canvasW = Int(safeLW) + safeGutter + Int(safeRW)
        let canvasH = max(Int(safeLH), Int(safeRH))

        // CoreGraphics coordinate system has origin at bottom-left
        let leftY = verticalOriginY(itemHeight: safeLH, canvasHeight: CGFloat(canvasH), alignment: options.alignment)
        let rightY = verticalOriginY(itemHeight: safeRH, canvasHeight: CGFloat(canvasH), alignment: options.alignment)

        return ComputedLayout(
            leftDrawSize: CGSize(width: safeLW, height: safeLH),
            rightDrawSize: CGSize(width: safeRW, height: safeRH),
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            leftOrigin: CGPoint(x: 0, y: leftY),
            rightOrigin: CGPoint(x: safeLW + CGFloat(safeGutter), y: rightY)
        )
    }

    public static func composite(
        left leftImage: CGImage,
        right rightImage: CGImage,
        options: SpreadCompositionOptions
    ) throws -> CGImage {
        let croppedLeft = try crop(leftImage, insets: options.leftCrop)
        let croppedRight = try crop(rightImage, insets: options.rightCrop)

        let layout = computeLayout(
            leftSize: CGSize(width: croppedLeft.width, height: croppedLeft.height),
            rightSize: CGSize(width: croppedRight.width, height: croppedRight.height),
            options: options
        )

        try ImageDecoder.validateDimensions(width: layout.canvasWidth, height: layout.canvasHeight)

        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: layout.canvasWidth,
                height: layout.canvasHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw DocumentError.exportFailed("Unable to allocate CoreGraphics sRGB context for spread")
        }

        ctx.interpolationQuality = .high
        let bg = options.backgroundColor
        ctx.setFillColor(red: bg.red, green: bg.green, blue: bg.blue, alpha: bg.alpha)
        ctx.fill(CGRect(x: 0, y: 0, width: layout.canvasWidth, height: layout.canvasHeight))

        ctx.draw(croppedLeft, in: CGRect(origin: layout.leftOrigin, size: layout.leftDrawSize))
        ctx.draw(croppedRight, in: CGRect(origin: layout.rightOrigin, size: layout.rightDrawSize))

        guard let output = ctx.makeImage() else {
            throw DocumentError.exportFailed("Failed to produce composited spread image")
        }
        return output
    }

    private static func verticalOriginY(
        itemHeight: CGFloat,
        canvasHeight: CGFloat,
        alignment: SpreadVerticalAlignment
    ) -> CGFloat {
        switch alignment {
        case .top:
            return canvasHeight - itemHeight
        case .center:
            return ((canvasHeight - itemHeight) / 2.0).rounded()
        case .bottom:
            return 0
        }
    }
}
