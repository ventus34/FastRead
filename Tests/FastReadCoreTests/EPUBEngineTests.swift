import CoreGraphics
@testable import FastReadCore
import Foundation
import Testing
@preconcurrency import WebKit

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

    @Test("EPUB offline WKContentRuleList compiles cleanly without error")
    @MainActor
    func offlineContentRuleListCompiles() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "WKRuleStore")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try #require(WKContentRuleListStore(url: dir))
        let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { cont in
            store.compileContentRuleList(
                forIdentifier: "FastReadOfflineTestRule",
                encodedContentRuleList: EPUBSanitizer.offlineContentRuleListJSON
            ) { list, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let list {
                    cont.resume(returning: list)
                } else {
                    cont.resume(throwing: DocumentError.corruptedDocument("No rule list returned"))
                }
            }
        }
        #expect(compiled.identifier == "FastReadOfflineTestRule")
    }

    @Test("Fixed-layout EPUB with composite XHTML disables Double mode and does not skip pages")
    @MainActor
    func compositeFixedEPUBDisablesDoubleMode() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBCompositeFixed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 400, height: 600, red: 200, green: 50, blue: 50)
        let img2 = try TestFixtures.makeSolidCGImage(width: 400, height: 600, red: 50, green: 200, blue: 50)
        let epubURL = dir.appendingPathComponent("composite_fixed.epub")
        try TestFixtures.makeFixedLayoutRTLEPUB(
            to: epubURL,
            page1JPEG: try TestFixtures.encodeJPEG(img1),
            page2PNG: try TestFixtures.encodePNG(img2)
        )

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let loaded = try await DocumentLoader.open(url: epubURL)
        #expect(loaded.capabilities.supportsDoublePage == false)
        #expect(loaded.capabilities.supportsContinuous == false)
        #expect(loaded.capabilities.supportsOriginalExport == true)

        // Even if a saved state had doublePage, ReaderSession must clamp to singlePage
        let saved = DocumentReadingState(
            canonicalPath: loaded.identity.canonicalPath,
            title: loaded.metadata.title,
            format: .epubFixed,
            fileSize: loaded.identity.fileSize,
            contentFingerprint: loaded.identity.contentFingerprint,
            locator: .epub(resourceHref: "OPS/p1.xhtml", anchor: nil, textOffset: nil, progression: nil),
            direction: .rightToLeft,
            layout: .doublePage
        )
        let session = ReaderSession(sourceURL: epubURL, loaded: loaded, savedState: saved, stateStore: store)
        #expect(session.layout == .singlePage)
        #expect(session.currentPageIndex == 0)
        session.nextPage()
        #expect(session.currentPageIndex == 1)
    }

    @Test("Reflowable EPUB ReaderSession tracks activePageIndex, intra-chapter step handler, and same-section jumps")
    @MainActor
    func reflowableSessionActivePageAndStepHandler() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBSession")
        defer { try? FileManager.default.removeItem(at: dir) }

        let heroImg = try TestFixtures.makeSolidCGImage(width: 400, height: 600, red: 40, green: 90, blue: 180)
        let ornImg = try TestFixtures.makeSolidCGImage(width: 32, height: 32, red: 10, green: 10, blue: 10)
        let epubURL = dir.appendingPathComponent("reflow.epub")
        try TestFixtures.makeReflowableEPUB3(
            to: epubURL,
            largeImgData: try TestFixtures.encodeJPEG(heroImg),
            smallOrnamentData: try TestFixtures.encodePNG(ornImg)
        )

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: epubURL, stateStore: store)
        #expect(session.activePageIndex == 0)

        session.nextChapter()
        #expect(session.currentEPUBSpineIndex == 1)
        #expect(session.activePageIndex == 1)

        // Snapshot export on active section 2 must invoke captureWebSnapshotHandler
        var capturedSnapshot = false
        session.captureWebSnapshotHandler = {
            capturedSnapshot = true
            return try TestFixtures.makeSolidCGImage(width: 100, height: 100, red: 255, green: 255, blue: 255)
        }
        _ = try await session.renderExportImage(forPage: session.activePageIndex)
        #expect(capturedSnapshot == true)

        // Intra-chapter step handler intercepts nextPage()/previousPage()
        var recordedDeltas: [Int] = []
        session.epubWebStepHandler = { delta in
            recordedDeltas.append(delta)
            return true
        }
        session.nextPage()
        session.previousPage()
        #expect(recordedDeltas == [1, -1])

        // Same-section locator jump must bump navigationRequestID
        let navBefore = session.navigationRequestID
        session.applyLocator(.epub(resourceHref: "OEBPS/text/ch2.xhtml", anchor: "p2", textOffset: 42, progression: 0.5))
        #expect(session.navigationRequestID != navBefore)
        #expect(session.currentEPUBTextOffset == 42)

        // When WebView step handler returns false (e.g. before load), previousPage() jumps to end of previous chapter
        session.epubWebStepHandler = { _ in false }
        session.previousPage()
        #expect(session.currentEPUBSpineIndex == 0)
        #expect(session.currentEPUBProgression == 1.0)
    }

    @Test("EPUBSanitizer preserves prose with 'one = 5', keeps XHTML valid with multiple on* handlers, and blocks entity-encoded javascript URLs")
    func sanitizerPreservesProseAndValidXHTML() {
        let xhtml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <body onload="init()" onmouseover="evil()">
          <p>In formula one = 5 and only = "true", once = 1 &amp; 2 &lt; 5.</p>
          <img/onload="pwn()" src="../images/hero.jpg" alt="hero"/>
          <a href="&#106;av&#x09;ascript:alert(1)" onclick="bad1()" onfocus="bad2()">Link</a>
        </body>
        </html>
        """

        let clean = EPUBSanitizer.sanitizeHTML(xhtml)
        #expect(clean.contains("In formula one = 5 and only = \"true\", once = 1 &amp; 2 &lt; 5."))
        #expect(!clean.contains("onload"))
        #expect(!clean.contains("onmouseover"))
        #expect(!clean.contains("onclick"))
        #expect(!clean.contains("onfocus"))
        #expect(!clean.contains("javascript:"))
        #expect(clean.contains("href=\"#\""))

        // Strict XMLParser must accept the sanitized XHTML without duplicate-attribute errors
        let parser = XMLParser(data: Data(clean.utf8))
        parser.shouldResolveExternalEntities = false
        #expect(parser.parse() == true)
    }

    @Test("EPUB 3 Nav TOC preserves nested span titles, decodes anchors, and spine indices stay dense when dangling idref is skipped")
    func epub3NestedNavSpanAndDenseSpineIndices() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBNavSpine")
        defer { try? FileManager.default.removeItem(at: dir) }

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
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Nav Test</dc:title></metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="missing-item"/>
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
              <li><a href="ch1.xhtml#sec%201"><span class="num">1.</span> Introduction</a></li>
              <li><a href="ch2.xhtml">Chapter <span>Two</span></a></li>
            </ol>
          </nav>
        </body>
        </html>
        """
        let pageHTML = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>Body</p></body></html>"
        let epubURL = dir.appendingPathComponent("nav_spine.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data(containerXML.utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/nav.xhtml", data: Data(navXHTML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(pageHTML.utf8)),
            .init(path: "OEBPS/ch2.xhtml", data: Data(pageHTML.utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let pkg = await engine.package
        #expect(pkg.spine.map(\.index) == [0, 1])
        try #require(engine.toc.count == 2)
        #expect(engine.toc[0].title == "1. Introduction")
        #expect(engine.toc[1].title == "Chapter Two")
        #expect(engine.toc[0].locator == .epub(resourceHref: "OEBPS/ch1.xhtml", anchor: "sec 1", textOffset: nil, progression: nil))
    }
}
