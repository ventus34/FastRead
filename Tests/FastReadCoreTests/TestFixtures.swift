@preconcurrency import AppKit
import CLibArchive
import CoreGraphics
import CryptoKit
import FastReadCore
import Foundation
import ImageIO
@preconcurrency import PDFKit
import UniformTypeIdentifiers
import zlib

enum TestFixtures {
    static func makeTempDir(prefix: String = "FastReadTests") throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fileSHA256(_ url: URL) throws -> String {
        sha256Hex(try Data(contentsOf: url))
    }

    static func makeSolidCGImage(
        width: Int,
        height: Int,
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        alpha: UInt8 = 255
    ) throws -> CGImage {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw DocumentError.invalidImage("Unable to create test CGImage")
        }
        ctx.setFillColor(
            red: CGFloat(red) / 255.0,
            green: CGFloat(green) / 255.0,
            blue: CGFloat(blue) / 255.0,
            alpha: CGFloat(alpha) / 255.0
        )
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else {
            throw DocumentError.invalidImage("Unable to finalize test CGImage")
        }
        return img
    }

    static func encodePNG(_ image: CGImage) throws -> Data {
        try ExportService.encodeImage(image, format: .png)
    }

    static func encodeJPEG(_ image: CGImage, quality: Double = 0.9) throws -> Data {
        try ExportService.encodeImage(image, format: .jpeg, jpegQuality: quality)
    }

    static func pixelRGBA(of image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CGImage origin is bottom-left when drawn into CGContext; flip y so caller uses top-left (x, y)
        let flippedY = image.height - 1 - y
        ctx.draw(image, in: CGRect(x: -x, y: -flippedY, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    // MARK: - Synthetic ZIP Builder (Stored & Deflate, plus malicious flags for security tests)

    struct ZIPBuildItem {
        let path: String
        let data: Data
        let deflate: Bool
        let isSymlink: Bool
        let fakeUncompressedSize: UInt32?

        init(
            path: String,
            data: Data,
            deflate: Bool = false,
            isSymlink: Bool = false,
            fakeUncompressedSize: UInt32? = nil
        ) {
            self.path = path
            self.data = data
            self.deflate = deflate
            self.isSymlink = isSymlink
            self.fakeUncompressedSize = fakeUncompressedSize
        }
    }

    static func buildZIP(items: [ZIPBuildItem], to destinationURL: URL) throws {
        var fileBytes = Data()
        var centralDir = Data()

        for item in items {
            let nameData = Data(item.path.utf8)
            let crc = item.data.withUnsafeBytes { raw -> UInt32 in
                guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(truncatingIfNeeded: zlib.crc32(0, ptr, uInt(raw.count)))
            }

            let method: UInt16 = item.deflate ? 8 : 0
            let payload: Data = item.deflate ? try deflateRaw(item.data) : item.data
            let uncompSize = item.fakeUncompressedSize ?? UInt32(item.data.count)
            let compSize = UInt32(payload.count)
            let localOffset = UInt32(fileBytes.count)

            // Local File Header
            fileBytes.appendLE(UInt32(0x0403_4B50))
            fileBytes.appendLE(UInt16(20))
            fileBytes.appendLE(UInt16(0x0800)) // UTF-8
            fileBytes.appendLE(method)
            fileBytes.appendLE(UInt16(0))
            fileBytes.appendLE(UInt16(0))
            fileBytes.appendLE(crc)
            fileBytes.appendLE(compSize)
            fileBytes.appendLE(uncompSize)
            fileBytes.appendLE(UInt16(nameData.count))
            fileBytes.appendLE(UInt16(0))
            fileBytes.append(nameData)
            fileBytes.append(payload)

            // Central Directory Header
            centralDir.appendLE(UInt32(0x0201_4B50))
            centralDir.appendLE(UInt16((3 << 8) | 20)) // Unix host
            centralDir.appendLE(UInt16(20))
            centralDir.appendLE(UInt16(0x0800))
            centralDir.appendLE(method)
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(crc)
            centralDir.appendLE(compSize)
            centralDir.appendLE(uncompSize)
            centralDir.appendLE(UInt16(nameData.count))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            let unixMode: UInt32 = item.isSymlink ? (0o120777 << 16) : (0o100644 << 16)
            centralDir.appendLE(unixMode)
            centralDir.appendLE(localOffset)
            centralDir.append(nameData)
        }

        let cdOffset = UInt32(fileBytes.count)
        let cdSize = UInt32(centralDir.count)
        fileBytes.append(centralDir)

        // End of Central Directory
        fileBytes.appendLE(UInt32(0x0605_4B50))
        fileBytes.appendLE(UInt16(0))
        fileBytes.appendLE(UInt16(0))
        fileBytes.appendLE(UInt16(items.count))
        fileBytes.appendLE(UInt16(items.count))
        fileBytes.appendLE(cdSize)
        fileBytes.appendLE(cdOffset)
        fileBytes.appendLE(UInt16(0))

        try fileBytes.write(to: destinationURL, options: .atomic)
    }

    private static func deflateRaw(_ input: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_BEST_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw DocumentError.corruptedArchive("deflateInit2 failed") }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 32_768
        var buf = [UInt8](repeating: 0, count: chunkSize)

        input.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(rawIn.count)

            var res: Int32 = Z_OK
            repeat {
                res = buf.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_FINISH)
                }
                let have = chunkSize - Int(stream.avail_out)
                if have > 0 { output.append(buf, count: have) }
            } while res == Z_OK
        }
        return output
    }

    // MARK: - Synthetic PDF (612 x 792 pt with Outline & Searchable Text)

    @MainActor
    static func makeSyntheticPDF(to url: URL) throws {
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: pdfData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DocumentError.corruptedDocument("Cannot create PDF context")
        }

        let pages = [
            "Chapter One: FastRead PDF Alpha Verification",
            "Chapter Two: High Resolution Export Beta Sample"
        ]
        for text in pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(mediaBox)

            let attr = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 22),
                    .foregroundColor: NSColor.black
                ]
            )
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        let outline: [CFString: Any] = [
            kCGPDFOutlineChildren: [
                [kCGPDFOutlineTitle: "Chapter One", kCGPDFOutlineDestination: 1],
                [kCGPDFOutlineTitle: "Chapter Two", kCGPDFOutlineDestination: 2]
            ]
        ]
        CGPDFContextSetOutline(ctx, outline as CFDictionary)
        ctx.closePDF()

        try (pdfData as Data).write(to: url, options: .atomic)
    }

    @MainActor
    static func makeEncryptedPDF(to url: URL, userPassword: String, ownerPassword: String) throws {
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let auxInfo: [CFString: Any] = [
            kCGPDFContextUserPassword: userPassword,
            kCGPDFContextOwnerPassword: ownerPassword
        ]
        guard let consumer = CGDataConsumer(data: pdfData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, auxInfo as CFDictionary) else {
            throw DocumentError.corruptedDocument("Cannot create encrypted PDF context")
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(mediaBox)
        let attr = NSAttributedString(string: "Secret PDF Content", attributes: [.font: NSFont.systemFont(ofSize: 20)])
        ctx.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        try (pdfData as Data).write(to: url, options: .atomic)
    }

    static func makePDFWithEmbeddedImage(to url: URL, image: CGImage) throws {
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: pdfData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DocumentError.corruptedDocument("Cannot create PDF context")
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(mediaBox)
        ctx.draw(image, in: CGRect(x: 100, y: 200, width: 300, height: 300))
        ctx.endPDFPage()
        ctx.closePDF()
        try (pdfData as Data).write(to: url, options: .atomic)
    }

    static func buildCB7(items: [ZIPBuildItem], to destinationURL: URL) throws {
        guard let archive = archive_write_new() else {
            throw DocumentError.corruptedArchive("Unable to allocate 7z writer")
        }
        defer {
            _ = archive_write_close(archive)
            _ = archive_write_free(archive)
        }
        guard archive_write_set_format_7zip(archive) == FR_ARCHIVE_OK else {
            throw DocumentError.corruptedArchive("Unable to set 7z format")
        }
        let rc = destinationURL.path.withCString { cPath in
            archive_write_open_filename(archive, cPath)
        }
        guard rc == FR_ARCHIVE_OK else {
            throw DocumentError.corruptedArchive("Unable to open 7z output")
        }
        for item in items {
            guard let entry = archive_entry_new() else { continue }
            defer { archive_entry_free(entry) }
            item.path.withCString { cPath in
                archive_entry_set_pathname(entry, cPath)
            }
            if item.isSymlink {
                archive_entry_set_filetype(entry, UInt32(FR_AE_IFLNK))
                archive_entry_set_perm(entry, 0o777)
                "/etc/passwd".withCString { target in
                    archive_entry_set_symlink(entry, target)
                }
                archive_entry_set_size(entry, 0)
                _ = archive_write_header(archive, entry)
            } else {
                archive_entry_set_filetype(entry, UInt32(FR_AE_IFREG))
                archive_entry_set_perm(entry, 0o644)
                archive_entry_set_size(entry, Int64(item.data.count))
                guard archive_write_header(archive, entry) == FR_ARCHIVE_OK else {
                    throw DocumentError.corruptedArchive("Failed writing 7z header")
                }
                if !item.data.isEmpty {
                    _ = item.data.withUnsafeBytes { raw in
                        archive_write_data(archive, raw.baseAddress, raw.count)
                    }
                }
            }
        }
    }

    // MARK: - Synthetic EPUB 3 Fixed-Layout & Reflowable + EPUB 2 NCX

    static func makeReflowableEPUB3(to url: URL, largeImgData: Data, smallOrnamentData: Data) throws {
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Zażółć Gęślą Jaźń</dc:title>
            <dc:creator>FastRead Test Author</dc:creator>
            <dc:language>pl</dc:language>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
            <item id="ill1" href="images/hero.jpg" media-type="image/jpeg"/>
            <item id="orn1" href="images/ornament.png" media-type="image/png"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """

        let navXHTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body>
          <nav epub:type="toc">
            <ol>
              <li><a href="text/ch1.xhtml">Rozdział Pierwszy</a></li>
              <li><a href="text/ch2.xhtml">Rozdział Drugi</a></li>
            </ol>
          </nav>
        </body>
        </html>
        """

        let ch1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><script>window.pwned = true;</script></head>
        <body onload="alert(1)">
          <h1>Rozdział Pierwszy</h1>
          <p>Witaj świecie! To jest książka testowa z polskimi znakami: żółć, łąka, źdźbło.</p>
          <img src="../images/ornament.png" alt="ornament"/>
          <img src="../images/hero.jpg" alt="hero"/>
        </body>
        </html>
        """

        let ch2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <body>
          <h1>Rozdział Drugi</h1>
          <p>Druga ilustracja jest duplikatem pierwszej dla testu deduplikacji.</p>
          <img src="../images/hero.jpg" alt="duplicate-hero"/>
        </body>
        </html>
        """

        try buildZIP(items: [
            ZIPBuildItem(path: "mimetype", data: Data("application/epub+zip".utf8), deflate: false),
            ZIPBuildItem(path: "META-INF/container.xml", data: Data(containerXML.utf8), deflate: true),
            ZIPBuildItem(path: "OEBPS/content.opf", data: Data(opfXML.utf8), deflate: true),
            ZIPBuildItem(path: "OEBPS/nav.xhtml", data: Data(navXHTML.utf8), deflate: true),
            ZIPBuildItem(path: "OEBPS/text/ch1.xhtml", data: Data(ch1.utf8), deflate: true),
            ZIPBuildItem(path: "OEBPS/text/ch2.xhtml", data: Data(ch2.utf8), deflate: true),
            ZIPBuildItem(path: "OEBPS/images/hero.jpg", data: largeImgData, deflate: false),
            ZIPBuildItem(path: "OEBPS/images/ornament.png", data: smallOrnamentData, deflate: false)
        ], to: url)
    }

    static func makeFixedLayoutRTLEPUB(to url: URL, page1JPEG: Data, page2PNG: Data) throws {
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Manga Fixed RTL</dc:title>
            <meta property="rendition:layout">pre-paginated</meta>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/>
            <item id="p2" href="p2.xhtml" media-type="application/xhtml+xml"/>
            <item id="img1" href="img/01.jpg" media-type="image/jpeg"/>
            <item id="img2" href="img/02.png" media-type="image/png"/>
          </manifest>
          <spine toc="ncx" page-progression-direction="rtl">
            <itemref idref="p1"/>
            <itemref idref="p2"/>
          </spine>
        </package>
        """

        let ncxXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="np1" playOrder="1"><navLabel><text>Page 1</text></navLabel><content src="p1.xhtml"/></navPoint>
            <navPoint id="np2" playOrder="2"><navLabel><text>Page 2</text></navLabel><content src="p2.xhtml"/></navPoint>
          </navMap>
        </ncx>
        """

        // Pure single-image page
        let p1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <body><img src="img/01.jpg"/></body>
        </html>
        """

        // Composite page with text overlay -> must NOT be treated as pure single-image original export!
        let p2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <body><img src="img/02.png"/><p>Overlay caption text</p></body>
        </html>
        """

        try buildZIP(items: [
            ZIPBuildItem(path: "META-INF/container.xml", data: Data(containerXML.utf8)),
            ZIPBuildItem(path: "OPS/package.opf", data: Data(opfXML.utf8)),
            ZIPBuildItem(path: "OPS/toc.ncx", data: Data(ncxXML.utf8)),
            ZIPBuildItem(path: "OPS/p1.xhtml", data: Data(p1.utf8)),
            ZIPBuildItem(path: "OPS/p2.xhtml", data: Data(p2.utf8)),
            ZIPBuildItem(path: "OPS/img/01.jpg", data: page1JPEG),
            ZIPBuildItem(path: "OPS/img/02.png", data: page2PNG)
        ], to: url)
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
