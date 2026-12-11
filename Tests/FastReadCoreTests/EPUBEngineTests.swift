@testable import FastReadCore
import Foundation
import Testing

@Suite("EPUB Engine, Illustrations, and Security Tests")
struct EPUBEngineTests {
    @Test("Reflowable EPUB 3 parses Unicode metadata, Nav TOC, searches text, strips scripts, and extracts illustrations losslessly")
    func reflowableEPUB3EndToEnd() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUB3")
        defer { try? FileManager.default.removeItem(at: dir) }

        let heroImg = try TestFixtures.makeSolidCGImage(width: 800, height: 1200, red: 50, green: 120, blue: 220)
        let heroJPEG = try TestFixtures.encodeJPEG(heroImg, quality: 0.91)
        let heroSHA = TestFixtures.sha256Hex(heroJPEG)

        let ornamentImg = try TestFixtures.makeSolidCGImage(width: 48, height: 48, red: 20, green: 20, blue: 20)
        let ornamentPNG = try TestFixtures.encodePNG(ornamentImg)

        let epubURL = dir.appendingPathComponent("novel.epub")
        try TestFixtures.makeReflowableEPUB3(to: epubURL, largeImgData: heroJPEG, smallOrnamentData: ornamentPNG)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let meta = await engine.metadata
        #expect(meta.title == "Zażółć Gęślą Jaźń")
        #expect(meta.format == .epubReflowable)
        #expect(engine.isFixedLayout == false)
        #expect(engine.toc.count == 2)
        #expect(engine.toc[0].title == "Rozdział Pierwszy")

        // Verify script & inline event handler stripping
        let served = try await engine.webResource(at: "OEBPS/text/ch1.xhtml")
        let servedHTML = String(data: served.data, encoding: .utf8) ?? ""
        #expect(!servedHTML.contains("<script>"))
        #expect(!servedHTML.contains("onload="))

        // Verify Unicode search
        let searchHits = await engine.search(query: "żółć")
        #expect(searchHits.count == 1)

        // Verify Illustrations Only: raw count = 3 (ornament + hero + duplicate hero)
        let allIll = await engine.illustrations(hideSmallOrnaments: false, hideDuplicates: false)
        #expect(allIll.count == 3)

        // Filtered count = 1 (ornament hidden, duplicate hero hidden)
        let filtered = await engine.illustrations(hideSmallOrnaments: true, hideDuplicates: true)
        #expect(filtered.count == 1)
        #expect(filtered[0].pixelWidth == 800)
        #expect(filtered[0].pixelHeight == 1200)

        let extractedBytes = try await engine.rawAssetData(at: filtered[0].archivePath)
        #expect(TestFixtures.sha256Hex(extractedBytes) == heroSHA)
    }

    @Test("Fixed-layout RTL EPUB parses NCX TOC, distinguishes single-image vs composite XHTML pages for Export Original")
    func fixedLayoutRTLEPUBAndOriginalEligibility() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBFixed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 600, height: 900, red: 180, green: 60, blue: 60)
        let p1JPEG = try TestFixtures.encodeJPEG(img1, quality: 0.88)
        let p1SHA = TestFixtures.sha256Hex(p1JPEG)

        let img2 = try TestFixtures.makeSolidCGImage(width: 600, height: 900, red: 60, green: 180, blue: 60)
        let p2PNG = try TestFixtures.encodePNG(img2)

        let epubURL = dir.appendingPathComponent("manga.epub")
        try TestFixtures.makeFixedLayoutRTLEPUB(to: epubURL, page1JPEG: p1JPEG, page2PNG: p2PNG)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let meta = await engine.metadata
        #expect(meta.format == .epubFixed)
        #expect(meta.defaultDirection == .rightToLeft)
        #expect(engine.toc.count == 2)

        // Page 0 is pure single-image -> Export Original succeeds with exact SHA-256
        let direct0 = try await engine.directOriginalImage(forSpineIndex: 0)
        #expect(direct0 != nil)
        #expect(TestFixtures.sha256Hex(direct0!.data) == p1SHA)

        // Page 1 has overlay text -> must NOT return direct single image for Original export
        let direct1 = try await engine.directOriginalImage(forSpineIndex: 1)
        #expect(direct1 == nil)
    }

    @Test("DRM-protected EPUB with encryption.xml fails with drmProtected error")
    func blocksDRMEPUB() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBDRM")
        defer { try? FileManager.default.removeItem(at: dir) }

        let encXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <EncryptedData xmlns="http://www.w3.org/2001/04/xmlenc#">
            <EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
          </EncryptedData>
        </encryption>
        """

        let epubURL = dir.appendingPathComponent("drm.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/encryption.xml", data: Data(encXML.utf8))
        ], to: epubURL)

        #expect {
            _ = try EPUBDocumentEngine(url: epubURL)
        } throws: { error in
            if case DocumentError.drmProtected = error { return true }
            return false
        }
    }
}
