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
        #expect(searchHits.first?.epubMatch == EPUBSearchMatch(text: "żółć", occurrence: 0))

        // Verify Illustrations Only: raw count = 3 (ornament + hero + duplicate hero)
        let allIll = await engine.illustrations(hideSmallOrnaments: false, hideDuplicates: false)
        #expect(allIll.count == 3)
        #expect(allIll.map(\.occurrenceIndex) == [1, 2, 3])
        #expect(allIll.map(\.chapterIndex) == [0, 0, 1])

        // Filtered count = 1 (ornament hidden, duplicate hero hidden)
        let filtered = await engine.illustrations(hideSmallOrnaments: true, hideDuplicates: true)
        #expect(filtered.count == 1)
        #expect(filtered[0].pixelWidth == 800)
        #expect(filtered[0].pixelHeight == 1200)

        let extractedBytes = try await engine.rawAssetData(at: filtered[0].archivePath)
        #expect(TestFixtures.sha256Hex(extractedBytes) == heroSHA)

        let illustration = try await engine.decodedIllustration(at: filtered[0].archivePath)
        #expect(illustration.width == 800 && illustration.height == 1200)
        let thumbnail = try await engine.illustrationThumbnail(at: filtered[0].archivePath, maxPixelSize: 240)
        #expect(thumbnail.width == 160 && thumbnail.height == 240)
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
        #expect(session.followEPUBLink(to: "OPS/p2.xhtml", anchor: "caption"))
        #expect(session.currentEPUBAnchor == "caption")
        #expect(session.currentPageIndex == 1)
        #expect(session.currentEPUBSpineIndex == 1)
        #expect(session.currentSpreadIndex == 1)
        session.nextPage()
        #expect(session.currentPageIndex == 1)
        session.previousPage()
        #expect(session.currentPageIndex == 0)
        #expect(session.currentEPUBAnchor == nil)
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
        #expect(session.currentEPUBTextOffset == nil)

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
        session.updateEPUBPosition(spineIndex: 0, requestID: session.navigationRequestID, progression: 0,
                                   textOffset: 0, pageLabel: "Page 1/1", atEnd: true)
        #expect(session.progressFraction < 1)
        session.jumpToPage(session.totalPages - 1)
        #expect(session.currentEPUBTextOffset == nil)
        #expect(session.progressFraction < 1)
        session.updateEPUBPosition(spineIndex: session.activePageIndex, requestID: session.navigationRequestID,
                                   progression: 0, textOffset: 0, pageLabel: "Page 1/1", atEnd: true)
        #expect(session.positionStatusLabel == "Page 1/1 · 100%")

        // Progress jumps use the same section navigation even when staying in the last section.
        let navAtEnd = session.navigationRequestID
        session.jumpToProgress(0.75)
        #expect(session.currentEPUBSpineIndex == 1)
        #expect(session.currentPageIndex == 1)
        #expect(session.currentEPUBProgression == 0.5)
        #expect(session.currentEPUBTextOffset == nil)
        #expect(session.currentEPUBPageLabel.isEmpty)
        #expect(!session.currentEPUBAtEnd)
        #expect(session.navigationRequestID == navAtEnd + 1)

        session.jumpToProgress(1)
        #expect(session.currentEPUBSpineIndex == 1)
        #expect(session.currentEPUBProgression == 1)
    }

    @Test("An EPUB anchor is consumed by its navigation, and the reading position survives reopening")
    @MainActor
    func epubPositionAfterAnchorIsRestored() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBResume")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = dir.appendingPathComponent("resume.epub")
        let image = try TestFixtures.makeSolidCGImage(width: 32, height: 32, red: 20, green: 30, blue: 40)
        try TestFixtures.makeReflowableEPUB3(
            to: epubURL, largeImgData: try TestFixtures.encodeJPEG(image), smallOrnamentData: try TestFixtures.encodePNG(image)
        )
        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: epubURL, stateStore: store)
        let href = "OEBPS/text/ch2.xhtml"
        let oldRequest = session.navigationRequestID
        #expect(session.followEPUBLink(to: href, anchor: "start"))
        let currentRequest = session.navigationRequestID
        session.updateEPUBPosition(spineIndex: 1, requestID: oldRequest, progression: 0.1, textOffset: 5, pageLabel: "")
        #expect(session.currentEPUBAnchor == "start")
        session.updateEPUBPosition(spineIndex: 1, requestID: currentRequest, progression: 0.2, textOffset: 10, pageLabel: "")
        #expect(session.currentEPUBAnchor == nil)
        session.updateEPUBPosition(spineIndex: 1, requestID: currentRequest, progression: 0.7, textOffset: 72, pageLabel: "")
        let expected = ReadingLocator.epub(resourceHref: href, anchor: nil, textOffset: 72, progression: 0.7)
        #expect(session.currentLocator() == expected)
        session.toggleBookmark()
        await session.persistNow()

        let reopened = try await ReaderSession.open(url: epubURL, stateStore: store)
        #expect(reopened.currentLocator() == expected)
        #expect(reopened.bookmarks.first?.locator == expected)
        reopened.applyLocator(.epub(resourceHref: href, anchor: "start", textOffset: 72, progression: 0.7))
        #expect(reopened.currentLocator() == expected)
    }

    @Test("EPUB resource paths round-trip reserved characters and search distinguishes repeated Unicode matches")
    @MainActor
    func epubEscapedResourcePathsAndSearchMatches() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBEscapes")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = dir.appendingPathComponent("escapes.epub")
        let chapterPath = "OPS/Chapter #1?.xhtml"
        let literalPercentPath = "OPS/Chapter %23.xhtml"
        let package = """
        <package xmlns:dc="http://purl.org/dc/elements/1.1/">
          <metadata><dc:title>Escapes</dc:title></metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="first" href="Chapter%20%231%3F.xhtml" media-type="application/xhtml+xml"/>
            <item id="second" href="Chapter%20%2523.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="first"/><itemref idref="second"/></spine>
        </package>
        """
        let nav = """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="toc"><ol><li><a href="Chapter%20%231%3F.xhtml#section%2520one">First</a></li></ol></nav>
        </body></html>
        """
        let chapter = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <p id="section%20one">🕊️ A first <em>café</em>.</p>
          <!-- café is not a displayed match -->
          <p>A second&#160;café.</p>
          <p>CAFÉ in another case.</p>
        </body></html>
        """
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OPS/book.opf\"/></rootfiles></container>".utf8)),
            .init(path: "OPS/book.opf", data: Data(package.utf8)),
            .init(path: "OPS/nav.xhtml", data: Data(nav.utf8)),
            .init(path: chapterPath, data: Data(chapter.utf8)),
            .init(path: literalPercentPath, data: Data("<html><body>Second chapter.</body></html>".utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        #expect(engine.spineHref(at: 0) == chapterPath)
        #expect(engine.spineHref(at: 1) == literalPercentPath)
        for path in [chapterPath, literalPercentPath] {
            let url = try #require(EPUBResourceURL.make(archivePath: path))
            let resource = try #require(EPUBResourceURL.resolve(url))
            #expect(resource.archivePath == path)
            #expect(try await engine.webResource(at: resource.archivePath).mimeType == "application/xhtml+xml")
        }
        let link = try #require(URL(string: "fastread://book/OPS/Chapter%20%231%3F.xhtml#section%2520one"))
        #expect(EPUBResourceURL.resolve(link)?.fragment == "section%20one")
        #expect(engine.toc.first?.locator == .epub(resourceHref: chapterPath, anchor: "section%20one", textOffset: nil, progression: nil))

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: epubURL, stateStore: store)
        await session.performSearch("cafe")
        #expect(session.searchResults.compactMap(\.epubMatch) == [
            EPUBSearchMatch(text: "café", occurrence: 0),
            EPUBSearchMatch(text: "café", occurrence: 1),
            EPUBSearchMatch(text: "CAFÉ", occurrence: 0)
        ])
        #expect(session.presentedSearchResult?.epubMatch?.occurrence == 0)
        session.nextSearchResult()
        #expect(session.presentedSearchResult?.epubMatch?.occurrence == 1)
        #expect(session.currentEPUBTextOffset == nil)
    }

    @Test("Fixed-layout EPUB pages with transformed or clipped artwork require WebKit")
    func detectsOnlyUnmodifiedFixedLayoutArtwork() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBTransform")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("images.zip")
        let image = try TestFixtures.makeSolidCGImage(width: 240, height: 120, red: 120, green: 30, blue: 25)
        try TestFixtures.buildZIP(items: [
            .init(path: "OPS/art.png", data: try TestFixtures.encodePNG(image))
        ], to: archiveURL)
        let archive = try ZIPArchive(url: archiveURL)
        let plainSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" width="100%" height="100%" viewBox="0 0 240 120">
          <image href="art.png" width="240" height="120"/>
        </svg>
        """
        let rotated = plainSVG.replacingOccurrences(of: "<image ", with: "<image transform=\"translate(120 0) rotate(90)\" ")
        let cropped = plainSVG.replacingOccurrences(of: "0 0 240 120", with: "0 0 100 120")
        let styled = "<html><head><style>img{object-fit:cover}</style></head><body><img src=\"art.png\"/></body></html>"
        let inlineClip = "<html><body><div style=\"overflow:hidden;width:80px\"><img src=\"art.png\"/></div></body></html>"

        #expect(EPUBParser.detectSingleImagePageAsset(xhtml: plainSVG, xhtmlPath: "OPS/page.svg", archive: archive) == "OPS/art.png")
        for markup in [rotated, cropped, styled, inlineClip] {
            #expect(EPUBParser.detectSingleImagePageAsset(xhtml: markup, xhtmlPath: "OPS/page.xhtml", archive: archive) == nil)
        }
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

    @Test("EPUBSanitizer preserves prose after commented script tags, strips base tags, and keeps inline-split words intact")
    func sanitizerCommentsInlineTagsAndEntities() {
        let html = """
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><base href="https://evil.example/"/></head>
        <body>
          <!-- legacy <script src="old.js"> unclosed inside comment -->
          <p><span>T</span>he quick&rsquo;s &mdash; caf&eacute;.</p>
        </body>
        </html>
        """
        let clean = EPUBSanitizer.sanitizeHTML(html)
        #expect(clean.contains("<span>T</span>he"))
        #expect(!clean.contains("<base"))
        #expect(EPUBSanitizer.resolvePath("/../../etc/passwd", relativeTo: "OEBPS/ch1.xhtml") == nil)

        let plain = EPUBSanitizer.extractPlainText(fromHTML: html)
        #expect(plain.contains("The quick’s — café."))
    }

    @Test("EPUB de-obfuscates IDPF and Adobe embedded fonts and extracts footnote popovers")
    func fontDeobfuscationAndFootnotes() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBFontFootnote")
        defer { try? FileManager.default.removeItem(at: dir) }

        let uid = "urn:uuid:12345678-1234-5678-1234-56789abcdef0"
        let originalFont = Data((0..<1200).map { UInt8($0 % 251) })
        // XOR once to obfuscate (same symmetric XOR operation!)
        let idpfObfuscated = EPUBDocumentEngine.deobfuscateFont(originalFont, method: .idpf, uniqueIdentifier: uid)
        let adobeObfuscated = EPUBDocumentEngine.deobfuscateFont(originalFont, method: .adobe, uniqueIdentifier: uid)
        #expect(idpfObfuscated != originalFont)
        #expect(adobeObfuscated != originalFont)

        let encXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/a.woff2"/></enc:CipherData>
          </enc:EncryptedData>
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/b.otf"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """
        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Fonts &amp; Notes</dc:title>
            <dc:identifier id="bookid">\(uid)</dc:identifier>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="f1" href="fonts/a.woff2" media-type="font/woff2"/>
            <item id="f2" href="fonts/b.otf" media-type="font/otf"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let ch1 = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body>
          <p>Main prose<a epub:type="noteref" href="ch1.xhtml#fn1">1</a>.</p>
          <aside id="fn1" epub:type="footnote"><p>Historical citation note.</p></aside>
        </body>
        </html>
        """
        let epubURL = dir.appendingPathComponent("fonts.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            .init(path: "META-INF/encryption.xml", data: Data(encXML.utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(ch1.utf8)),
            .init(path: "OEBPS/fonts/a.woff2", data: idpfObfuscated),
            .init(path: "OEBPS/fonts/b.otf", data: adobeObfuscated)
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        #expect(engine.embeddedFonts() == ["a.woff2", "b.otf"])
        let fontA = try await engine.webResource(at: "OEBPS/fonts/a.woff2").data
        let fontB = try await engine.webResource(at: "OEBPS/fonts/b.otf").data
        #expect(fontA == originalFont)
        #expect(fontB == originalFont)

        let note = await engine.extractFootnoteText(archivePath: "OEBPS/ch1.xhtml", fragment: "fn1")
        #expect(note?.text == "Historical citation note.")
    }

    @Test("ReaderSession resetZoom restores default font size in Global mode and EPUBPresentation generates highlight CSS")
    @MainActor
    func resetZoomInGlobalModeAndPresentation() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "GlobalZoom")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 40, red: 50, green: 50, blue: 50)
        let epubURL = dir.appendingPathComponent("book.epub")
        try TestFixtures.makeReflowableEPUB3(
            to: epubURL, largeImgData: try TestFixtures.encodeJPEG(img), smallOrnamentData: try TestFixtures.encodePNG(img)
        )

        let defaults = UserDefaults(suiteName: "FastReadTests.\(UUID().uuidString)")!
        let prefs = AppPreferences(defaults: defaults)
        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: epubURL, stateStore: store, preferences: prefs)
        #expect(session.usePerDocumentTypography == false)

        let defaultSize = TypographySettings.default.fontSize
        session.zoomIn()
        session.zoomIn()
        #expect(session.typography.fontSize == defaultSize + 2)
        session.resetZoom()
        #expect(session.typography.fontSize == defaultSize)

        let palette = EPUBReaderPalette(theme: .system, systemIsDark: true)
        #expect(palette.theme == .dark)
        #expect(EPUBReaderPresentation.stylesheet.contains("::highlight(fastread-search)"))
        let pres = EPUBReaderPresentation(typography: .default, palette: palette, layout: .singlePage, isFixed: false)
        #expect((pres.settings["surface"] as? String) == ReaderTheme.dark.surfaceHex)
    }

    @Test("EPUBSanitizer blocks leading-zero entities, extra URI schemes, SVG scripts, and handles malformed HTML without hanging")
    func sanitizerHardeningRegressions() {
        let html = """
        <html xmlns="http://www.w3.org/1999/xhtml">
        <body>
          <a href="&#0000000000000106;avascript:alert(1)">Bad</a>
          <script type="text/javascript">evil()</script foo="bar">
          <iframe src="https://evil.example"></iframe>
          <p data-x="a &gt; b">Safe prose</p>
        </body>
        </html>
        """
        let clean = EPUBSanitizer.sanitizeHTML(html)
        #expect(!clean.lowercased().contains("javascript:"))
        #expect(!clean.lowercased().contains("<script"))
        #expect(!clean.lowercased().contains("<iframe"))
        #expect(clean.contains("href=\"#\""))
        #expect(clean.contains("Safe prose"))

        #expect(EPUBSanitizer.resolvePath("mailto:user@example.com", relativeTo: "OEBPS/ch1.xhtml") == nil)
        #expect(EPUBSanitizer.resolvePath("ftp://host/file", relativeTo: "OEBPS/ch1.xhtml") == nil)
        #expect(EPUBSanitizer.resolvePath("a%5cb.xhtml", relativeTo: "OEBPS/ch1.xhtml") == nil)

        // Malformed unclosed quote tag must finish quickly in linear time
        let malformed = "<span \"" + String(repeating: "a", count: 4000)
        #expect(EPUBSanitizer.extractPlainText(fromHTML: malformed).isEmpty)

        // SVG script sanitization
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script><rect width=\"10\" height=\"10\"/></svg>"
        #expect(!EPUBSanitizer.sanitizeHTML(svg).lowercased().contains("<script"))
    }

    @Test("EPUBParser prefers epub:type=toc nav over earlier landmarks nav, rejects broken encryption.xml, and keeps co-authors")
    func epubNavPriorityEncryptionAndMetadata() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBMetaNav")
        defer { try? FileManager.default.removeItem(at: dir) }

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Main <span>Title</span></dc:title>
            <dc:creator>Author A</dc:creator>
            <dc:creator>Author B</dc:creator>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="art" href="art.svg" media-type="image/svg+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let navXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body>
          <nav epub:type="landmarks"><ol><li><a href="ch1.xhtml">Cover Landmark</a></li></ol></nav>
          <nav epub:type="toc"><ol><li><a href="ch1.xhtml">Real Chapter One</a></li></ol></nav>
        </body>
        </html>
        """
        let ch1 = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <!-- <img src="commented.jpg"/> -->
          <aside id="n1" data-expr="1 > 0"><p>Footnote body</p></aside>
        </body></html>
        """
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>evil()</script></svg>"

        let epubURL = dir.appendingPathComponent("nav_priority.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/nav.xhtml", data: Data(navXML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(ch1.utf8)),
            .init(path: "OEBPS/art.svg", data: Data(svg.utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let pkg = await engine.package
        #expect(pkg.title == "Main Title")
        #expect(pkg.author == "Author A, Author B")
        #expect(engine.toc.first?.title == "Real Chapter One")
        #expect(await engine.illustrationReferenceCount() == 0)
        let servedSVG = try await engine.webResource(at: "OEBPS/art.svg")
        #expect(!String(decoding: servedSVG.data, as: UTF8.self).contains("<script"))
        let fn = await engine.extractFootnoteText(archivePath: "OEBPS/ch1.xhtml", fragment: "n1")
        #expect(fn?.text == "Footnote body")

        let brokenEncURL = dir.appendingPathComponent("broken_enc.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/encryption.xml", data: Data("<encryption><unclosed".utf8))
        ], to: brokenEncURL)
        #expect {
            _ = try EPUBDocumentEngine(url: brokenEncURL)
        } throws: { error in
            if case DocumentError.corruptedDocument = error { return true }
            return false
        }
    }

    @Test("EPUBSanitizer neutralizes semicolon-less numeric entities and entity-encoded meta refresh")
    func sanitizerSemicolonlessAndMetaRefresh() {
        let html = """
        <html>
        <head>
          <meta http-equiv="&#x72;efresh" content="0;url=https://evil.example"/>
        </head>
        <body>
          <a href="&#106avascript:alert(1)">NoSemi</a>
        </body>
        </html>
        """
        let clean = EPUBSanitizer.sanitizeHTML(html)
        #expect(!clean.lowercased().contains("<meta"))
        #expect(clean.contains("href=\"#\""))
        #expect(!clean.lowercased().contains("javascript:"))
    }

    @Test("EPUBDocumentEngine.extractFootnoteText handles '>' before id and bare '<' with apostrophe in prose")
    func footnoteTagScanningAndBareAngleBracket() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUBFootnoteEdge")
        defer { try? FileManager.default.removeItem(at: dir) }

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Footnotes</dc:title>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let ch1 = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <aside data-expr="a > b" id="n2"><p>1 < 2, it's ok</p></aside>
          <p>Trailing outside chapter text</p>
        </body></html>
        """
        let epubURL = dir.appendingPathComponent("fn_edge.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(ch1.utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let fn = await engine.extractFootnoteText(archivePath: "OEBPS/ch1.xhtml", fragment: "n2")
        #expect(fn?.text == "1 < 2, it's ok")
    }

    @Test("EPUB3NavDelegate drops external/traversal hrefs promoting children and uses first child locator for grouping span")
    func epub3NavDropsBadHrefsAndGroupsSpans() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "EPUB3NavBad")
        defer { try? FileManager.default.removeItem(at: dir) }

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Nav Security</dc:title></metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """
        let navXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body>
          <nav epub:type="toc">
            <ol>
              <li>
                <span>Part I</span>
                <ol><li><a href="ch1.xhtml">Chapter 1</a></li></ol>
              </li>
              <li>
                <a href="https://evil.example/escape">External</a>
                <ol><li><a href="ch2.xhtml">Promoted Chapter 2</a></li></ol>
              </li>
              <li>
                <a href="../../secret.xhtml">Traversal</a>
              </li>
              <li>
                <span>Empty Group</span>
              </li>
            </ol>
          </nav>
        </body>
        </html>
        """
        let pageHTML = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>Body</p></body></html>"
        let epubURL = dir.appendingPathComponent("nav_bad.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/nav.xhtml", data: Data(navXML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(pageHTML.utf8)),
            .init(path: "OEBPS/ch2.xhtml", data: Data(pageHTML.utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        try #require(engine.toc.count == 2)
        #expect(engine.toc[0].title == "Part I")
        #expect(engine.toc[0].locator == .epub(resourceHref: "OEBPS/ch1.xhtml", anchor: nil, textOffset: nil, progression: nil))
        #expect(engine.toc[1].title == "Promoted Chapter 2")
        #expect(engine.toc[1].locator == .epub(resourceHref: "OEBPS/ch2.xhtml", anchor: nil, textOffset: nil, progression: nil))
    }

    @Test("EPUBSanitizer decodes extended HTML5 entities, footnote extraction ignores scripts/comments, and malformed Adobe font ID returns untouched bytes")
    func extendedEntitiesFootnoteFilteringAndAdobeFontValidation() async throws {
        let plain = EPUBSanitizer.extractPlainText(fromHTML: "<p>A &rarr; B, &alpha; &sup2; &ne; 0</p>")
        #expect(plain.contains("→"))
        #expect(plain.contains("α"))
        #expect(plain.contains("²"))
        #expect(plain.contains("≠"))

        let fontBytes = Data((0..<64).map { UInt8($0) })
        let untouched = EPUBDocumentEngine.deobfuscateFont(fontBytes, method: .adobe, uniqueIdentifier: "not-a-valid-hex-uuid!!")
        #expect(untouched == fontBytes)

        let dir = try TestFixtures.makeTempDir(prefix: "EPUBFootnoteStrip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Strip Test</dc:title></metadata>
          <manifest><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let ch1 = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <!-- <aside id="fnX"><p>Commented decoy</p></aside> -->
          <script>var s = '<aside id="fnX"><p>Script decoy</p></aside>';</script>
          <style>.x { content: 'id="fnX"'; }</style>
          <aside id="fnX"><p>Real footnote text.</p></aside>
        </body></html>
        """
        let epubURL = dir.appendingPathComponent("fn_strip.epub")
        try TestFixtures.buildZIP(items: [
            .init(path: "META-INF/container.xml", data: Data("<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>".utf8)),
            .init(path: "OEBPS/content.opf", data: Data(opfXML.utf8)),
            .init(path: "OEBPS/ch1.xhtml", data: Data(ch1.utf8))
        ], to: epubURL)

        let engine = try EPUBDocumentEngine(url: epubURL)
        let fn = await engine.extractFootnoteText(archivePath: "OEBPS/ch1.xhtml", fragment: "fnX")
        #expect(fn?.text == "Real footnote text.")
    }
}
