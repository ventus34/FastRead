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
    public static func extractImages(fromPDFAt url: URL, password: String? = nil) -> [ExtractedPDFImage] {
        guard let cgDoc = CGPDFDocument(url as CFURL) else { return [] }
        if cgDoc.isEncrypted && !cgDoc.isUnlocked {
            if let password {
                _ = password.withCString { cgDoc.unlockWithPassword($0) }
            }
            guard cgDoc.isUnlocked else { return [] }
        }

        let pageCount = cgDoc.numberOfPages
        var results: [ExtractedPDFImage] = []
        var occurrenceCounter = 0

        for oneBasedPage in 1...max(1, pageCount) {
            if Task.isCancelled { break }
            guard oneBasedPage <= pageCount,
                  let page = cgDoc.page(at: oneBasedPage),
                  let pageDict = page.dictionary else { continue }

            var visitedObjects = Set<UInt>()
            extractFromDictionary(
                pageDict,
                pageIndex: oneBasedPage - 1,
                occurrenceCounter: &occurrenceCounter,
                visitedObjects: &visitedObjects,
                results: &results
            )
        }
        return results
    }

    private static func extractFromDictionary(
        _ dict: CGPDFDictionaryRef,
        pageIndex: Int,
        occurrenceCounter: inout Int,
        visitedObjects: inout Set<UInt>,
        results: inout [ExtractedPDFImage]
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
                    occurrenceCounter: &occurrenceCounter,
                    visitedObjects: &visitedObjects,
                    results: &results
                )
            } else if subtype == "Image" {
                if let extracted = extractImageStream(
                    entry.stream,
                    dict: streamDict,
                    resourceName: entry.name,
                    pageIndex: pageIndex,
                    occurrenceIndex: occurrenceCounter + 1
                ) {
                    occurrenceCounter += 1
                    results.append(extracted)
                }
            }
        }
    }

    private static func extractImageStream(
        _ stream: CGPDFStreamRef,
        dict: CGPDFDictionaryRef,
        resourceName: String,
        pageIndex: Int,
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

        // Skip 1-bit stencil image masks used for glyphs/decorations unless large.
        var isImageMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &isImageMask), isImageMask != 0 {
            return nil
        }

        var format: CGPDFDataFormat = .raw
        guard let cfData = CGPDFStreamCopyData(stream, &format) else { return nil }
        let rawData = cfData as Data
        guard !rawData.isEmpty else { return nil }

        let hasSMask = hasDictionaryOrStream(dict, key: "SMask")
        let hasMask = hasDictionaryOrStream(dict, key: "Mask")
        let hasCustomDecode = hasArray(dict, key: "Decode")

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
            height: height
        ), let pngData = try? ExportService.encodeImage(cgImage, format: .png) {
            outputData = pngData
            fileExt = "png"
        } else {
            return nil
        }

        let sha = SHA256.hash(data: outputData).map { String(format: "%02x", $0) }.joined()
        let filename = "page\(pageIndex + 1)_\(resourceName).\(fileExt)"
        let ref = "pdf:p\(pageIndex):\(occurrenceIndex):\(resourceName)"

        let item = IllustrationItem(
            id: ref,
            archivePath: ref,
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
            pdfObjectRef: ref
        )
        return ExtractedPDFImage(item: item, data: outputData)
    }

    private static func decodeRawPDFImage(
        data: Data,
        format: CGPDFDataFormat,
        dict: CGPDFDictionaryRef,
        width: Int,
        height: Int
    ) -> CGImage? {
        if format == .jpegEncoded || format == .JPEG2000 {
            return try? ImageDecoder.decodeImage(data: data)
        }

        var bpcInt: CGPDFInteger = 8
        _ = CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bpcInt)
        let bpc = Int(bpcInt)
        guard bpc == 1 || bpc == 2 || bpc == 4 || bpc == 8 || bpc == 16 else { return nil }

        guard let colorSpaceInfo = resolveColorSpace(dict: dict) else { return nil }
        let components = colorSpaceInfo.components
        let bitsPerPixel = bpc * components
        let bytesPerRow = (width * bitsPerPixel + 7) / 8
        guard data.count >= bytesPerRow * height else { return nil }

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        return CGImage(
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
                           let iccSpace = CGColorSpace(iccData: iccData) {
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

    private static func hasArray(_ dict: CGPDFDictionaryRef, key: String) -> Bool {
        var arr: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(dict, key, &arr)
    }
}
