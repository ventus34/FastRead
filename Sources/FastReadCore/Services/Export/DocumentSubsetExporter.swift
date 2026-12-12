import CoreGraphics
import Foundation
import zlib

public enum DocumentSubsetExporter {
    public static func exportSubsetPDF(
        pageIndices: [Int],
        engine: DocumentEngineKind,
        sourceURL: URL,
        destinationURL: URL,
        renderPage: @Sendable (Int) async throws -> CGImage,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard !pageIndices.isEmpty else {
            throw DocumentError.exportFailed("No pages selected for PDF export.")
        }
        try ExportService.validateDestination(destinationURL, sourceDocumentURL: sourceURL)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if case .pdf(let pdfEngine) = engine {
            let tempURL = destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".fastread-pdf-\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try await pdfEngine.exportSubsetPDF(pageIndices: pageIndices, to: tempURL)
            try Task.checkCancellation()
            try replaceDestinationAtomically(with: tempURL, destinationURL: destinationURL)
            progress?(pageIndices.count, pageIndices.count)
            return
        }

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData) else {
            throw DocumentError.exportFailed("Unable to allocate PDF output consumer.")
        }

        var defaultMediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &defaultMediaBox, nil) else {
            throw DocumentError.exportFailed("Unable to create PDF graphics context.")
        }

        for (step, pageIdx) in pageIndices.enumerated() {
            try Task.checkCancellation()
            let cg = try await renderPage(pageIdx)
            try Task.checkCancellation()

            var pageBox = CGRect(x: 0, y: 0, width: max(1, cg.width), height: max(1, cg.height))
            let boxData = withUnsafeBytes(of: &pageBox) {
                CFDataCreate(nil, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
            }
            let pageInfo: [CFString: Any] = boxData.map { [kCGPDFContextMediaBox: $0] } ?? [:]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            ctx.draw(cg, in: pageBox)
            ctx.endPDFPage()
            progress?(step + 1, pageIndices.count)
        }
        ctx.closePDF()

        try Task.checkCancellation()
        try (pdfData as Data).write(to: destinationURL, options: .atomic)
    }

    public static func exportSubsetCBZ(
        pageIndices: [Int],
        sourceURL: URL,
        destinationURL: URL,
        format: ExportImageFormat,
        jpegQuality: Double,
        preferOriginal: Bool,
        originalPayload: @Sendable (Int) async throws -> (data: Data, fileExtension: String)?,
        renderPage: @Sendable (Int) async throws -> CGImage,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard !pageIndices.isEmpty else {
            throw DocumentError.exportFailed("No pages selected for CBZ export.")
        }
        try ExportService.validateDestination(destinationURL, sourceDocumentURL: sourceURL)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var entries: [(filename: String, data: Data)] = []
        entries.reserveCapacity(pageIndices.count)

        for (step, pageIdx) in pageIndices.enumerated() {
            try Task.checkCancellation()
            let itemData: Data
            let ext: String

            if preferOriginal, let orig = try await originalPayload(pageIdx) {
                itemData = orig.data
                ext = orig.fileExtension.isEmpty ? "png" : orig.fileExtension
            } else {
                let cg = try await renderPage(pageIdx)
                let effectiveFormat: ExportImageFormat = (format == .original) ? .png : format
                itemData = try ExportService.encodeImage(cg, format: effectiveFormat, jpegQuality: jpegQuality)
                ext = effectiveFormat.fileExtension
            }

            let name = String(format: "%04d.%@", step + 1, ext)
            entries.append((filename: name, data: itemData))
            progress?(step + 1, pageIndices.count)
        }

        try Task.checkCancellation()
        let zipData = try buildStoredZIPData(entries: entries)
        try Task.checkCancellation()
        try zipData.write(to: destinationURL, options: .atomic)
    }

    public static func buildStoredZIPData(entries: [(filename: String, data: Data)]) throws -> Data {
        var fileBytes = Data()
        var centralDir = Data()

        guard entries.count <= Int(UInt16.max) else {
            throw DocumentError.exportFailed("Too many pages for standard CBZ archive.")
        }

        for entry in entries {
            try Task.checkCancellation()
            let nameData = Data(entry.filename.utf8)
            guard nameData.count <= Int(UInt16.max),
                  entry.data.count <= Int(UInt32.max),
                  fileBytes.count <= Int(UInt32.max) else {
                throw DocumentError.exportFailed("Archive entry '\(entry.filename)' exceeds CBZ size bounds.")
            }

            let crc = entry.data.withUnsafeBytes { raw -> UInt32 in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                var c: uLong = 0
                var offset = 0
                let maxChunk = 64 * 1024 * 1024
                while offset < raw.count {
                    let step = min(maxChunk, raw.count - offset)
                    c = zlib.crc32(c, base.advanced(by: offset), uInt(step))
                    offset += step
                }
                return UInt32(truncatingIfNeeded: c)
            }

            let size32 = UInt32(entry.data.count)
            let localOffset = UInt32(fileBytes.count)

            // Local File Header (30 bytes + name)
            fileBytes.appendLE(UInt32(0x0403_4B50))
            fileBytes.appendLE(UInt16(20))
            fileBytes.appendLE(UInt16(0x0800)) // UTF-8 filename flag
            fileBytes.appendLE(UInt16(0))      // Stored
            fileBytes.appendLE(UInt16(0))
            fileBytes.appendLE(UInt16(0))
            fileBytes.appendLE(crc)
            fileBytes.appendLE(size32)
            fileBytes.appendLE(size32)
            fileBytes.appendLE(UInt16(nameData.count))
            fileBytes.appendLE(UInt16(0))
            fileBytes.append(nameData)
            fileBytes.append(entry.data)

            // Central Directory Header (46 bytes + name)
            centralDir.appendLE(UInt32(0x0201_4B50))
            centralDir.appendLE(UInt16((3 << 8) | 20))
            centralDir.appendLE(UInt16(20))
            centralDir.appendLE(UInt16(0x0800))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(crc)
            centralDir.appendLE(size32)
            centralDir.appendLE(size32)
            centralDir.appendLE(UInt16(nameData.count))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt32(0o100644 << 16))
            centralDir.appendLE(localOffset)
            centralDir.append(nameData)
        }

        guard fileBytes.count <= Int(UInt32.max), centralDir.count <= Int(UInt32.max) else {
            throw DocumentError.exportFailed("CBZ archive exceeds 4 GB ZIP32 offset limit.")
        }

        let cdOffset = UInt32(fileBytes.count)
        let cdSize = UInt32(centralDir.count)
        fileBytes.append(centralDir)

        // End of Central Directory (22 bytes)
        fileBytes.appendLE(UInt32(0x0605_4B50))
        fileBytes.appendLE(UInt16(0))
        fileBytes.appendLE(UInt16(0))
        fileBytes.appendLE(UInt16(entries.count))
        fileBytes.appendLE(UInt16(entries.count))
        fileBytes.appendLE(cdSize)
        fileBytes.appendLE(cdOffset)
        fileBytes.appendLE(UInt16(0))

        return fileBytes
    }

    private static func replaceDestinationAtomically(with tempURL: URL, destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
    }
}

private extension Data {
    mutating func appendLE(_ v: UInt16) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
