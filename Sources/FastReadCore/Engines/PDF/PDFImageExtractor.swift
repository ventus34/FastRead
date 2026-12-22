import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ExtractedPDFImage: Sendable {
    public let item: IllustrationItem
    public let data: Data
}

public enum PDFImageExtractor {
    private static let maxExtractedStreamBytes = 100 * 1024 * 1024

    public static func extractImages(fromPDFAt url: URL, password: String? = nil) -> [ExtractedPDFImage] {
        var images: [ExtractedPDFImage] = []
        extract(fromPDFAt: url, password: password, onlyPageIndex: nil, onlyID: nil) {
            images.append($0)
        }
        return images
    }

    /// The gallery index retains metadata only. Each encoded payload is released after visiting it.
    public static func extractIllustrationItems(fromPDFAt url: URL, password: String? = nil) -> [IllustrationItem] {
        var items: [IllustrationItem] = []
        extract(fromPDFAt: url, password: password, onlyPageIndex: nil, onlyID: nil) {
            items.append($0.item)
        }
        return items
    }

    public static func extractImageData(fromPDFAt url: URL, password: String? = nil, pageIndex: Int, id: String) -> Data? {
        var data: Data?
        extract(fromPDFAt: url, password: password, onlyPageIndex: pageIndex, onlyID: id) {
            data = $0.data
        }
        return data
    }

    private static func extract(
        fromPDFAt url: URL,
        password: String?,
        onlyPageIndex: Int?,
        onlyID: String?,
        visit: (ExtractedPDFImage) -> Void
    ) {
        guard let cgDoc = CGPDFDocument(url as CFURL) else { return }
        if cgDoc.isEncrypted && !cgDoc.isUnlocked {
            if let password {
                _ = password.withCString { cgDoc.unlockWithPassword($0) }
            }
            guard cgDoc.isUnlocked else { return }
        }

        let pageCount = cgDoc.numberOfPages
        guard pageCount > 0 else { return }
        var occurrenceCounter = 0

        let pageRange: ClosedRange<Int>
        if let onlyPageIndex {
            guard (0..<pageCount).contains(onlyPageIndex) else { return }
            let oneBased = onlyPageIndex + 1
            pageRange = oneBased...oneBased
        } else {
            pageRange = 1...pageCount
        }

        for oneBasedPage in pageRange {
            if Task.isCancelled { break }
            guard let page = cgDoc.page(at: oneBasedPage),
                  let pageDict = page.dictionary else { continue }

            var visitedObjects = Set<UInt>()
            var pageImageOrdinal = 0
            extractFromDictionary(
                pageDict,
                pageIndex: oneBasedPage - 1,
                pageImageOrdinal: &pageImageOrdinal,
                occurrenceCounter: &occurrenceCounter,
                visitedObjects: &visitedObjects,
                onlyID: onlyID,
                visit: visit
            )
        }
    }

    private static func extractFromDictionary(
        _ dict: CGPDFDictionaryRef,
        pageIndex: Int,
        pageImageOrdinal: inout Int,
        occurrenceCounter: inout Int,
        visitedObjects: inout Set<UInt>,
        onlyID: String?,
        visit: (ExtractedPDFImage) -> Void
    ) {
        var resourcesDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict, "Resources", &resourcesDict),
              let resources = resourcesDict else { return }

        var xObjectDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjectDict),
              let xObjects = xObjectDict else { return }

        struct Context {
            var streams: [(name: String, stream: CGPDFStreamRef)] = []
        }
        var ctx = Context()
        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            CGPDFDictionaryApplyFunction(xObjects, { keyPtr, object, info in
                guard let info else { return }
                let box = info.assumingMemoryBound(to: Context.self)
                var streamRef: CGPDFStreamRef?
                if CGPDFObjectGetValue(object, .stream, &streamRef), let stream = streamRef {
                    let name = String(cString: keyPtr)
                    box.pointee.streams.append((name: name, stream: stream))
                }
            }, ctxPtr)
        }

        ctx.streams.sort { NaturalSort.compare($0.name, $1.name) == .orderedAscending }

        for entry in ctx.streams {
            if Task.isCancelled { break }
            let rawID = unsafeBitCast(entry.stream, to: UInt.self)
            guard visitedObjects.insert(rawID).inserted else { continue }
            guard let streamDict = CGPDFStreamGetDictionary(entry.stream) else { continue }

            var subtypePtr: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(streamDict, "Subtype", &subtypePtr),
                  let subtypeC = subtypePtr else { continue }
            let subtype = String(cString: subtypeC)

            if subtype == "Form" {
                extractFromDictionary(
                    streamDict,
                    pageIndex: pageIndex,
                    pageImageOrdinal: &pageImageOrdinal,
                    occurrenceCounter: &occurrenceCounter,
                    visitedObjects: &visitedObjects,
                    onlyID: onlyID,
                    visit: visit
                )
            } else if subtype == "Image" {
                pageImageOrdinal += 1
                let exactID = "pdf:p\(pageIndex):\(pageImageOrdinal):\(entry.name)"
                if let onlyID, exactID != onlyID {
                    continue
                }
                autoreleasepool {
                    if let extracted = extractImageStream(
                        entry.stream,
                        dict: streamDict,
                        resourceName: entry.name,
                        pageIndex: pageIndex,
                        id: exactID,
                        occurrenceIndex: occurrenceCounter + 1
                    ) {
                        occurrenceCounter += 1
                        visit(extracted)
                    }
                }
                if onlyID != nil { return }
            }
        }
    }

    private static func extractImageStream(
        _ stream: CGPDFStreamRef,
        dict: CGPDFDictionaryRef,
        resourceName: String,
        pageIndex: Int,
        id exactID: String,
        occurrenceIndex: Int
    ) -> ExtractedPDFImage? {
        var widthInt: CGPDFInteger = 0
        var heightInt: CGPDFInteger = 0
        guard CGPDFDictionaryGetInteger(dict, "Width", &widthInt),
              CGPDFDictionaryGetInteger(dict, "Height", &heightInt),
              widthInt > 0, heightInt > 0 else { return nil }

        let width = Int(widthInt)
        let height = Int(heightInt)
        guard (try? ImageDecoder.validateDimensions(width: width, height: height)) != nil else {
            return nil
        }
        guard Int64(width) * Int64(height) <= 100_000_000 else {
            return nil
        }

        // Skip 1-bit stencil image masks used for glyphs/decorations unless large.
        var isImageMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &isImageMask), isImageMask != 0 {
            return nil
        }

        // Fast pre-check on declared raw /Length before asking CoreGraphics to copy/decompress the stream.
        var declaredLength: CGPDFInteger = 0
        if CGPDFDictionaryGetInteger(dict, "Length", &declaredLength),
           declaredLength > maxExtractedStreamBytes {
            return nil
        }
        // Note: CoreGraphics CGPDFStreamCopyData decompresses FlateDecode before returning the buffer.
        var format: CGPDFDataFormat = .raw
        guard let cfData = CGPDFStreamCopyData(stream, &format) else { return nil }
        let rawData = cfData as Data
        guard !rawData.isEmpty, rawData.count <= maxExtractedStreamBytes else { return nil }

        let hasSMask = hasDictionaryOrStream(dict, key: "SMask")
        let hasMask = hasDictionaryOrStream(dict, key: "Mask")
        let decodeArray = readDecodeArray(dict)
        let hasCustomDecode = decodeArray.map { !isIdentityDecodeArray($0) } ?? false

        let outputData: Data
        let fileExt: String

        if format == .jpegEncoded && !hasSMask && !hasMask && !hasCustomDecode {
            outputData = rawData
            fileExt = "jpg"
        } else if format == .JPEG2000 && !hasSMask && !hasMask && !hasCustomDecode {
            outputData = rawData
            fileExt = "jp2"
        } else if let cgImage = decodeRawPDFImage(
            data: rawData,
            format: format,
            dict: dict,
            width: width,
            height: height,
            decodeArray: decodeArray
        ) {
            let finalImage: CGImage?
            if hasSMask {
                guard let smaskImage = decodeSMaskImage(from: dict) else { return nil }
                finalImage = applyAlphaMask(smaskImage, to: cgImage)
            } else if hasMask {
                // Skip hard-mask/color-key-mask streams we cannot reconstruct accurately instead of exporting corrupted alpha.
                return nil
            } else {
                finalImage = cgImage
            }
            guard let finalImage, let pngData = try? ImageEncoder.encode(finalImage, format: .png) else {
                return nil
            }
            outputData = pngData
            fileExt = "png"
        } else {
            return nil
        }

        let sha = SHA256.hash(data: outputData).map { String(format: "%02x", $0) }.joined()
        let filename = "page\(pageIndex + 1)_\(resourceName).\(fileExt)"

        let item = IllustrationItem(
            id: exactID,
            archivePath: exactID,
            filename: filename,
            fileExtension: fileExt,
            chapterIndex: pageIndex,
            chapterTitle: "Page \(pageIndex + 1)",
            occurrenceIndex: occurrenceIndex,
            pixelWidth: width,
            pixelHeight: height,
            byteSize: UInt64(outputData.count),
            sha256: sha,
            locator: .pdf(pageIndex: pageIndex, verticalFraction: nil),
            pdfObjectRef: exactID
        )
        return ExtractedPDFImage(item: item, data: outputData)
    }

    private static func decodeRawPDFImage(
        data: Data,
        format: CGPDFDataFormat,
        dict: CGPDFDictionaryRef,
        width: Int,
        height: Int,
        decodeArray: [CGFloat]?
    ) -> CGImage? {
        if format == .jpegEncoded || format == .JPEG2000 {
            guard let base = try? ImageDecoder.decodeImage(data: data) else { return nil }
            if let decodeArray, !isIdentityDecodeArray(decodeArray) {
                if decodeArray == [1, 0], let gray = applyGrayInversion(to: base) {
                    return gray
                }
                return nil
            }
            return base
        }

        var bpcInt: CGPDFInteger = 8
        _ = CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bpcInt)
        let bpc = Int(bpcInt)
        guard bpc == 1 || bpc == 2 || bpc == 4 || bpc == 8 || bpc == 16 else { return nil }

        guard let colorSpaceInfo = resolveColorSpace(dict: dict) else { return nil }
        let components = colorSpaceInfo.components
        let (bitsPerPixel, bppOverflow) = bpc.multipliedReportingOverflow(by: components)
        guard !bppOverflow else { return nil }
        let (rowBits, rbOverflow) = width.multipliedReportingOverflow(by: bitsPerPixel)
        guard !rbOverflow else { return nil }
        let bytesPerRow = (rowBits + 7) / 8
        let (requiredBytes, reqOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !reqOverflow, data.count >= requiredBytes else { return nil }

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        let validDecode = (decodeArray?.count == components * 2) ? decodeArray : nil
        if decodeArray != nil && validDecode == nil {
            return nil
        }
        return validDecode.map { arr in
            arr.withUnsafeBufferPointer { ptr in
                CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: bpc,
                    bitsPerPixel: bitsPerPixel,
                    bytesPerRow: bytesPerRow,
                    space: colorSpaceInfo.space,
                    bitmapInfo: bitmapInfo,
                    provider: provider,
                    decode: ptr.baseAddress,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            }
        } ?? CGImage(
            width: width,
            height: height,
            bitsPerComponent: bpc,
            bitsPerPixel: bitsPerPixel,
            bytesPerRow: bytesPerRow,
            space: colorSpaceInfo.space,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func isIdentityDecodeArray(_ decode: [CGFloat]) -> Bool {
        guard decode.count >= 2 && decode.count % 2 == 0 else { return false }
        for i in stride(from: 0, to: decode.count, by: 2) {
            if abs(decode[i] - 0.0) > 1e-6 || abs(decode[i + 1] - 1.0) > 1e-6 {
                return false
            }
        }
        return true
    }

    private static func readDecodeArray(_ dict: CGPDFDictionaryRef) -> [CGFloat]? {
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "Decode", &arr), let arr else { return nil }
        let count = CGPDFArrayGetCount(arr)
        guard count > 0 && count <= 16 else { return nil }
        var values: [CGFloat] = []
        values.reserveCapacity(count)
        for i in 0..<count {
            var real: CGPDFReal = 0
            if CGPDFArrayGetNumber(arr, i, &real) {
                values.append(real)
            } else {
                return nil
            }
        }
        return values
    }

    private static func decodeSMaskImage(from dict: CGPDFDictionaryRef) -> CGImage? {
        var smaskStream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(dict, "SMask", &smaskStream),
              let smaskStream,
              let smaskDict = CGPDFStreamGetDictionary(smaskStream) else { return nil }
        var w: CGPDFInteger = 0
        var h: CGPDFInteger = 0
        guard CGPDFDictionaryGetInteger(smaskDict, "Width", &w),
              CGPDFDictionaryGetInteger(smaskDict, "Height", &h),
              w > 0, h > 0,
              (try? ImageDecoder.validateDimensions(width: Int(w), height: Int(h))) != nil,
              Int64(w) * Int64(h) <= 100_000_000 else { return nil }
        var fmt: CGPDFDataFormat = .raw
        guard let cfData = CGPDFStreamCopyData(smaskStream, &fmt) else { return nil }
        let data = cfData as Data
        guard !data.isEmpty, data.count <= maxExtractedStreamBytes else { return nil }
        return decodeRawPDFImage(
            data: data,
            format: fmt,
            dict: smaskDict,
            width: Int(w),
            height: Int(h),
            decodeArray: readDecodeArray(smaskDict)
        )
    }

    private static func applyAlphaMask(_ smask: CGImage, to image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let maskCtx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        maskCtx.draw(smask, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let maskData = maskCtx.makeImage()?.dataProvider?.data,
              let maskProvider = CGDataProvider(data: maskData),
              let mask = CGImage(
                maskWidth: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: w,
                provider: maskProvider,
                decode: [1, 0],
                shouldInterpolate: true
              ),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: h), mask: mask)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func applyGrayInversion(to image: CGImage) -> CGImage? {
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let data = ctx.data else { return nil }
        let count = image.width * image.height
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<count {
            ptr[i] = 255 &- ptr[i]
        }
        return ctx.makeImage()
    }

    private static func resolveColorSpace(dict: CGPDFDictionaryRef) -> (space: CGColorSpace, components: Int)? {
        var csNamePtr: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, "ColorSpace", &csNamePtr), let csNamePtr {
            switch String(cString: csNamePtr) {
            case "DeviceRGB":
                return (CGColorSpaceCreateDeviceRGB(), 3)
            case "DeviceGray":
                return (CGColorSpaceCreateDeviceGray(), 1)
            case "DeviceCMYK":
                return (CGColorSpaceCreateDeviceCMYK(), 4)
            default:
                return nil
            }
        }

        var csArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "ColorSpace", &csArray), let csArray,
           CGPDFArrayGetCount(csArray) >= 2 {
            var kindPtr: UnsafePointer<CChar>?
            if CGPDFArrayGetName(csArray, 0, &kindPtr), let kindPtr,
               String(cString: kindPtr) == "ICCBased" {
                var profileStream: CGPDFStreamRef?
                if CGPDFArrayGetStream(csArray, 1, &profileStream), let profileStream,
                   let profileDict = CGPDFStreamGetDictionary(profileStream) {
                    var nInt: CGPDFInteger = 0
                    if CGPDFDictionaryGetInteger(profileDict, "N", &nInt) {
                        var fmt: CGPDFDataFormat = .raw
                        if let iccData = CGPDFStreamCopyData(profileStream, &fmt),
                           let iccSpace = CGColorSpace(iccData: iccData),
                           iccSpace.numberOfComponents == Int(nInt) {
                            return (iccSpace, Int(nInt))
                        }
                        switch nInt {
                        case 1: return (CGColorSpaceCreateDeviceGray(), 1)
                        case 3: return (CGColorSpaceCreateDeviceRGB(), 3)
                        case 4: return (CGColorSpaceCreateDeviceCMYK(), 4)
                        default: break
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func hasDictionaryOrStream(_ dict: CGPDFDictionaryRef, key: String) -> Bool {
        var obj: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dict, key, &obj)
    }
}
