import CoreGraphics
import Foundation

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

        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".fastread-pdf-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if case .pdf(let pdfEngine) = engine {
            try await pdfEngine.exportSubsetPDF(pageIndices: pageIndices, to: tempURL)
            try Task.checkCancellation()
            try replaceDestinationAtomically(with: tempURL, destinationURL: destinationURL)
            progress?(pageIndices.count, pageIndices.count)
            return
        }

        // Stream directly to a temp PDF file instead of buffering the entire document in RAM.
        guard let consumer = CGDataConsumer(url: tempURL as CFURL) else {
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
        try replaceDestinationAtomically(with: tempURL, destinationURL: destinationURL)
    }

    public static func exportSubsetCBZ(
        pageIndices: [Int],
        sourceURL: URL,
        destinationURL: URL,
        format: ExportImageFormat,
        jpegQuality: Double,
        preferOriginal: Bool,
        requireOriginal: Bool = false,
        originalPayload: @Sendable (Int) async throws -> (data: Data, fileExtension: String)?,
        renderPage: @Sendable (Int) async throws -> CGImage,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard !pageIndices.isEmpty else {
            throw DocumentError.exportFailed("No pages selected for CBZ export.")
        }
        guard pageIndices.count < Int(UInt16.max) else {
            throw DocumentError.exportFailed("Too many pages for standard CBZ archive.")
        }
        try ExportService.validateDestination(destinationURL, sourceDocumentURL: sourceURL)
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(".fastread-cbz-\(UUID().uuidString).cbz")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw DocumentError.exportFailed("Unable to create temporary CBZ file.")
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        var handleClosed = false
        defer {
            if !handleClosed { try? handle.close() }
        }

        // Stream entries straight to disk, keeping only the central directory headers in memory.
        var centralDir = Data()
        var currentOffset: UInt64 = 0
        let padWidth = max(4, String(pageIndices.count).count)

        for (step, pageIdx) in pageIndices.enumerated() {
            try Task.checkCancellation()
            let itemData: Data
            let ext: String

            if preferOriginal, let orig = try await originalPayload(pageIdx) {
                itemData = orig.data
                ext = orig.fileExtension.isEmpty ? "png" : orig.fileExtension
            } else if preferOriginal && requireOriginal {
                throw DocumentError.exportFailed("Original asset is unavailable for page \(pageIdx + 1).")
            } else {
                let cg = try await renderPage(pageIdx)
                let effectiveFormat: ExportImageFormat = (format == .original) ? .png : format
                itemData = try ImageEncoder.encode(cg, format: effectiveFormat, jpegQuality: jpegQuality)
                ext = effectiveFormat.fileExtension
            }

            try Task.checkCancellation()
            let number = String(step + 1)
            let padded = String(repeating: "0", count: max(0, padWidth - number.count)) + number
            let name = "\(padded).\(ext)"
            let nameData = Data(name.utf8)

            guard nameData.count < Int(UInt16.max),
                  UInt64(itemData.count) < UInt64(UInt32.max),
                  currentOffset < UInt64(UInt32.max) else {
                throw DocumentError.exportFailed("Archive entry '\(name)' exceeds CBZ ZIP32 size bounds.")
            }

            let crc = CRC32.compute(itemData)
            let size32 = UInt32(itemData.count)
            let localOffset = UInt32(currentOffset)
            let entryBytes = UInt64(30) + UInt64(nameData.count) + UInt64(itemData.count)
            let (nextOffset, overflow) = currentOffset.addingReportingOverflow(entryBytes)
            guard !overflow, nextOffset < UInt64(UInt32.max) else {
                throw DocumentError.exportFailed("CBZ archive exceeds 4 GB ZIP32 offset limit.")
            }

            try handle.write(contentsOf: makeLocalHeader(nameData: nameData, crc: crc, size: size32))
            try handle.write(contentsOf: itemData)
            currentOffset = nextOffset

            centralDir.append(
                makeCentralDirectoryHeader(nameData: nameData, crc: crc, size: size32, localOffset: localOffset)
            )

            progress?(step + 1, pageIndices.count)
        }

        try Task.checkCancellation()
        guard currentOffset < UInt64(UInt32.max),
              UInt64(centralDir.count) < UInt64(UInt32.max) else {
            throw DocumentError.exportFailed("CBZ archive exceeds 4 GB ZIP32 offset limit.")
        }

        let eocd = makeEOCD(
            entryCount: UInt16(pageIndices.count),
            centralDirectorySize: UInt32(centralDir.count),
            centralDirectoryOffset: UInt32(currentOffset)
        )

        try handle.write(contentsOf: centralDir)
        try handle.write(contentsOf: eocd)
        try handle.close()
        handleClosed = true

        try Task.checkCancellation()
        try replaceDestinationAtomically(with: tempURL, destinationURL: destinationURL)
    }

    public static func buildStoredZIPData(entries: [(filename: String, data: Data)]) throws -> Data {
        var fileBytes = Data()
        var centralDir = Data()

        guard entries.count < Int(UInt16.max) else {
            throw DocumentError.exportFailed("Too many pages for standard CBZ archive.")
        }

        for entry in entries {
            try Task.checkCancellation()
            let nameData = Data(entry.filename.utf8)
            guard nameData.count < Int(UInt16.max),
                  entry.data.count < Int(UInt32.max),
                  fileBytes.count < Int(UInt32.max) else {
                throw DocumentError.exportFailed("Archive entry '\(entry.filename)' exceeds CBZ size bounds.")
            }

            let crc = CRC32.compute(entry.data)
            let size32 = UInt32(entry.data.count)
            let localOffset = UInt32(fileBytes.count)

            fileBytes.append(makeLocalHeader(nameData: nameData, crc: crc, size: size32))
            fileBytes.append(entry.data)

            centralDir.append(
                makeCentralDirectoryHeader(nameData: nameData, crc: crc, size: size32, localOffset: localOffset)
            )
        }

        guard fileBytes.count <= Int(UInt32.max), centralDir.count <= Int(UInt32.max) else {
            throw DocumentError.exportFailed("CBZ archive exceeds 4 GB ZIP32 offset limit.")
        }

        let cdOffset = UInt32(fileBytes.count)
        let cdSize = UInt32(centralDir.count)
        fileBytes.append(centralDir)
        fileBytes.append(
            makeEOCD(
                entryCount: UInt16(entries.count),
                centralDirectorySize: cdSize,
                centralDirectoryOffset: cdOffset
            )
        )

        return fileBytes
    }

    private static func makeLocalHeader(nameData: Data, crc: UInt32, size: UInt32) -> Data {
        var header = Data()
        header.reserveCapacity(30 + nameData.count)
        header.appendLE(UInt32(0x0403_4B50))
        header.appendLE(UInt16(20))
        header.appendLE(UInt16(0x0800)) // UTF-8 filename flag
        header.appendLE(UInt16(0))      // Stored
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(crc)
        header.appendLE(size)
        header.appendLE(size)
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))
        header.append(nameData)
        return header
    }

    private static func makeCentralDirectoryHeader(
        nameData: Data,
        crc: UInt32,
        size: UInt32,
        localOffset: UInt32
    ) -> Data {
        var header = Data()
        header.reserveCapacity(46 + nameData.count)
        header.appendLE(UInt32(0x0201_4B50))
        header.appendLE(UInt16((3 << 8) | 20))
        header.appendLE(UInt16(20))
        header.appendLE(UInt16(0x0800))
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(crc)
        header.appendLE(size)
        header.appendLE(size)
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(UInt16(0))
        header.appendLE(UInt32(0o100644 << 16))
        header.appendLE(localOffset)
        header.append(nameData)
        return header
    }

    private static func makeEOCD(
        entryCount: UInt16,
        centralDirectorySize: UInt32,
        centralDirectoryOffset: UInt32
    ) -> Data {
        var eocd = Data()
        eocd.reserveCapacity(22)
        eocd.appendLE(UInt32(0x0605_4B50))
        eocd.appendLE(UInt16(0))
        eocd.appendLE(UInt16(0))
        eocd.appendLE(entryCount)
        eocd.appendLE(entryCount)
        eocd.appendLE(centralDirectorySize)
        eocd.appendLE(centralDirectoryOffset)
        eocd.appendLE(UInt16(0))
        return eocd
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
