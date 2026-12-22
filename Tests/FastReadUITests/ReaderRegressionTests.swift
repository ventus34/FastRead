@preconcurrency import AppKit
@testable import FastRead
import FastReadCore
import SwiftUI
import Testing
import WebKit

@Suite("Reader view regressions", .serialized)
@MainActor
struct ReaderRegressionTests {
    private func readerWebView(body: String, match: String) async throws -> WKWebView {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 650, height: 500), configuration: config)
        view.loadHTMLString("<html><body>\(body)</body></html>", baseURL: nil)
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(20))
            if !view.isLoading { break }
        }
        try #require(!view.isLoading)
        let presentation = EPUBReaderPresentation(
            typography: .default, palette: .init(theme: .paper, systemIsDark: false),
            layout: .singlePage, isFixed: false
        )
        let target: [String: Any] = [
            "navigationID": "1", "anchor": "", "offset": -1, "preferTextOffset": false,
            "progression": 0.0, "matchText": match, "matchOccurrence": 0
        ]
        _ = try await view.callAsyncJavaScript(EPUBReaderScript.install, arguments: [
            "css": EPUBReaderPresentation.stylesheet, "initialSettings": presentation.settings,
            "initialTarget": target
        ], in: nil, contentWorld: .defaultClient)
        return view
    }

    @Test("EPUB search finds the correct occurrences across whitespace nodes and line breaks")
    func searchAcrossMarkup() async throws {
        let view = try await readerWebView(
            body: "<p id='first'><b>One</b> <i>two</i></p><p id='second'>One<br/>two</p><p id='third'>One two</p>",
            match: "One two"
        )
        let result = try await view.callAsyncJavaScript("""
            const results = [];
            for (let occurrence = 0; occurrence < 3; occurrence++) {
              window.fastreadReader.navigate({
                navigationID: String(occurrence + 1), anchor: '', offset: -1,
                progression: 0, matchText: 'One two', matchOccurrence: occurrence
              });
              const highlight = CSS.highlights.get('fastread-search');
              results.push(highlight ? [...highlight][0].startContainer.parentElement.closest('p').id : 'missing');
            }
            return results;
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        #expect(result as? [String] == ["first", "second", "third"])
    }

    @Test("Multi-node selection and legacy annotation restore highlight the exact quote")
    func annotationAcrossMarkup() async throws {
        let view = try await readerWebView(body: "<p><b>One</b> <i>two</i>! next</p>", match: "")
        let result = try await view.callAsyncJavaScript("""
            const range = document.createRange();
            range.setStart(document.querySelector('b').firstChild, 0);
            range.setEnd(document.querySelector('i').firstChild, 3);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            const metadata = window.fastreadReader.captureSelection();
            window.fastreadReader.setAnnotations([{...metadata, color: 'yellow'}]);
            const restored = [...CSS.highlights.get('fastread-hl-yellow')][0].toString();
            window.fastreadReader.setAnnotations([{...metadata, textLength: metadata.quote.length, color: 'yellow'}]);
            const legacyRestored = [...CSS.highlights.get('fastread-hl-yellow')][0].toString();
            return [metadata.quote, restored, legacyRestored];
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        #expect(result as? [String] == ["One two", "One two", "One two"])
    }

    @Test("A footnote outside the EPUB spine opens at its anchor and returns to the reading position")
    func supplementalFootnoteNavigation() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("footnotes.epub")
        let container = """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
              <rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """
        let package = """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Footnote test</dc:title></metadata>
              <manifest>
                <item id="main" href="main.xhtml" media-type="application/xhtml+xml"/>
                <item id="notes" href="notes.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="main"/></spine>
            </package>
            """
        let main = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body><p>Reading position</p></body></html>
            """
        let notes = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
              <p style="height: 1400px">Earlier note</p>
              <p id="note">Target footnote</p><p style="height: 800px">More notes</p>
            </body></html>
            """
        try DocumentSubsetExporter.buildStoredZIPData(entries: [
            ("mimetype", Data("application/epub+zip".utf8)), ("META-INF/container.xml", Data(container.utf8)),
            ("book.opf", Data(package.utf8)), ("main.xhtml", Data(main.utf8)), ("notes.xhtml", Data(notes.utf8))
        ]).write(to: url)
        let session = try await ReaderSession.open(url: url,
            stateStore: ReadingStateStore(fileURL: directory.appendingPathComponent("state.json")),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        guard case .epub(let engine) = session.engine else {
            Issue.record("Expected EPUB engine")
            return
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 750, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EPUBWebReaderView(session: session, epubEngine: engine,
            palette: .init(theme: .paper, systemIsDark: false))))
        window.contentView = host
        window.orderBack(nil)
        defer {
            host.rootView = AnyView(EmptyView())
            window.close()
            window.contentView = nil
        }

        func findCanvas(_ view: NSView) -> EPUBWebCanvas? {
            if let canvas = view as? EPUBWebCanvas { return canvas }
            for child in view.subviews {
                if let canvas = findCanvas(child) { return canvas }
            }
            return nil
        }
        for _ in 0..<250 {
            if findCanvas(host)?.displayedWebView != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let canvas = try #require(findCanvas(host))
        let readingWebView = try #require(canvas.displayedWebView)
        #expect(readingWebView.url?.path == "/main.xhtml")
        let locator = session.currentLocator()
        #expect(session.followEPUBLink(to: "notes.xhtml", anchor: "note"))
        for _ in 0..<250 {
            if session.isDisplayingSupplementalEPUBPage { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.isDisplayingSupplementalEPUBPage)
        let noteWebView = try #require(canvas.displayedWebView)
        #expect(noteWebView.url?.path == "/notes.xhtml")
        #expect(noteWebView.url?.fragment == "note")
        let visible = try await noteWebView.callAsyncJavaScript(
            "const rect = document.getElementById('note').getBoundingClientRect(); return rect.bottom > 0 && rect.top < innerHeight;",
            arguments: [:], in: nil, contentWorld: .defaultClient)
        #expect(visible as? Bool == true)
        session.goBack()
        for _ in 0..<250 {
            if canvas.displayedWebView?.url?.path == "/main.xhtml" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(canvas.displayedWebView?.url?.path == "/main.xhtml")
        #expect(!session.isDisplayingSupplementalEPUBPage)
        #expect(session.activePageIndex == 0)
        #expect(session.currentLocator().isEquivalent(to: locator))
    }

    @Test("Closing the reader releases the session and unregisters keyboard handlers")
    func readerWindowReleasesSession() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("reader.cbz")
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try DocumentSubsetExporter.buildStoredZIPData(entries: [("01.png", png), ("02.png", png)]).write(to: url)
        var session: ReaderSession? = try await ReaderSession.open(
            url: url, stateStore: ReadingStateStore(fileURL: directory.appendingPathComponent("state.json")),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        )
        weak let weakSession = session
        var window: NSWindow? = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 950, height: 660),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window?.isReleasedWhenClosed = false
        var host: NSHostingView<AnyView>? = NSHostingView(rootView: AnyView(ReaderWindowView(session: try #require(session))))
        window?.contentView = host
        window?.orderBack(nil)
        for _ in 0..<50 {
            if ActiveSessionRegistry.shared.activeSessions().contains(where: { $0 === session }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ActiveSessionRegistry.shared.activeSessions().contains(where: { $0 === session }))
        host?.rootView = AnyView(EmptyView())
        try await Task.sleep(for: .milliseconds(250))
        window?.close()
        window?.contentView = nil
        host = nil
        window = nil
        session = nil
        for _ in 0..<100 {
            if weakSession == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(weakSession == nil)
    }
}
