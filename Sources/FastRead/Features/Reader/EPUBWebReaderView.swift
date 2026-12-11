@preconcurrency import AppKit
import FastReadCore
import SwiftUI
@preconcurrency import WebKit

private let fastReadScheme = "fastread"

final class FastReadURLSchemeHandler: NSObject, WKURLSchemeHandler {
    private let epubEngine: EPUBDocumentEngine

    init(epubEngine: EPUBDocumentEngine) {
        self.epubEngine = epubEngine
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(DocumentError.missingResource("Empty URL"))
            return
        }

        // URL format: fastread://book/<archivePath>
        var relativePath = url.path
        if relativePath.hasPrefix("/") {
            relativePath = String(relativePath.dropFirst())
        }
        let decodedPath = relativePath.removingPercentEncoding ?? relativePath

        Task {
            do {
                let (data, mime) = try await epubEngine.webResource(at: decodedPath)
                let response = URLResponse(
                    url: url,
                    mimeType: mime,
                    expectedContentLength: data.count,
                    textEncodingName: mime.contains("html") || mime.contains("css") ? "utf-8" : nil
                )
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

struct EPUBWebReaderView: NSViewRepresentable {
    @Bindable var session: ReaderSession
    let epubEngine: EPUBDocumentEngine

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, epubEngine: epubEngine)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.add(context.coordinator, contentWorld: .defaultClient, name: "fastreadBridge")

        let schemeHandler = FastReadURLSchemeHandler(epubEngine: epubEngine)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: fastReadScheme)
        config.userContentController = controller
        config.preferences.isElementFullscreenEnabled = false

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.webView = webView

        // Register snapshot handler for Export Rendered Page
        session.captureWebSnapshotHandler = { [weak webView] in
            guard let webView else {
                throw DocumentError.exportFailed("Web reader view is not active")
            }
            let snapConfig = WKSnapshotConfiguration()
            let nsImage: NSImage = try await withCheckedThrowingContinuation { cont in
                webView.takeSnapshot(with: snapConfig) { image, error in
                    if let error {
                        cont.resume(throwing: error)
                    } else if let image {
                        cont.resume(returning: image)
                    } else {
                        cont.resume(throwing: DocumentError.exportFailed("Empty WebKit snapshot"))
                    }
                }
            }
            guard let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw DocumentError.exportFailed("Unable to convert snapshot to CGImage")
            }
            return cg
        }

        // Compile content rule list blocking ALL non-fastread requests (remote images, CSS imports, fonts, etc.)
        let blockRules = """
        [
          {
            "trigger": { "url-filter": "^(?!fastread:).*" },
            "action": { "type": "block" }
          }
        ]
        """
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "FastReadOfflineBlocklist",
            encodedContentRuleList: blockRules
        ) { ruleList, _ in
            Task { @MainActor in
                if let ruleList {
                    controller.add(ruleList)
                }
                context.coordinator.loadCurrentSpineIfNeeded(force: true)
            }
        }

        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.session = session
        context.coordinator.loadCurrentSpineIfNeeded(force: false)
        context.coordinator.applyTypographyAndLayoutIfChanged()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var session: ReaderSession
        let epubEngine: EPUBDocumentEngine
        weak var webView: WKWebView?

        private var loadedSpineIndex: Int?
        private var lastTypography: TypographySettings?
        private var lastLayout: ReadingLayout?
        private var isDocumentReady = false

        init(session: ReaderSession, epubEngine: EPUBDocumentEngine) {
            self.session = session
            self.epubEngine = epubEngine
        }

        func loadCurrentSpineIfNeeded(force: Bool) {
            guard let webView else { return }
            let targetIndex = session.metadata.format == .epubFixed ? session.currentPageIndex : session.currentEPUBSpineIndex
            guard force || loadedSpineIndex != targetIndex else { return }
            guard let href = epubEngine.spineHref(at: targetIndex) else { return }

            loadedSpineIndex = targetIndex
            isDocumentReady = false
            let encoded = href.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? href
            if let url = URL(string: "\(fastReadScheme)://book/\(encoded)") {
                webView.load(URLRequest(url: url))
            }
        }

        func applyTypographyAndLayoutIfChanged() {
            guard isDocumentReady else { return }
            let typo = session.typography
            let layout = session.layout
            if typo == lastTypography && layout == lastLayout {
                return
            }
            lastTypography = typo
            lastLayout = layout
            injectReaderController(restorePosition: true)
        }

        // MARK: - WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            if url.scheme == fastReadScheme {
                var path = url.path
                if path.hasPrefix("/") { path = String(path.dropFirst()) }
                let decodedPath = path.removingPercentEncoding ?? path
                if let spineIdx = epubEngine.spineIndex(forHref: decodedPath),
                   spineIdx != loadedSpineIndex {
                    loadedSpineIndex = spineIdx
                    session.currentEPUBSpineIndex = spineIdx
                    session.currentEPUBAnchor = url.fragment
                    session.currentEPUBTextOffset = nil
                    session.currentEPUBProgression = 0
                }
                decisionHandler(.allow)
                return
            }

            // Open external http/https links only on explicit user click
            if navigationAction.navigationType == .linkActivated,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isDocumentReady = true
            lastTypography = session.typography
            lastLayout = session.layout
            injectReaderController(restorePosition: true)
        }

        // MARK: - WKScriptMessageHandler (WKContentWorld.defaultClient)

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "fastreadBridge",
                  let dict = message.body as? [String: Any],
                  let event = dict["event"] as? String else { return }

            switch event {
            case "positionChanged":
                if let prog = dict["progression"] as? Double {
                    session.currentEPUBProgression = min(1.0, max(0.0, prog))
                }
                if let offset = dict["textOffset"] as? Int {
                    session.currentEPUBTextOffset = offset
                }
                if let pageLabel = dict["pageLabel"] as? String {
                    session.currentEPUBPageLabel = pageLabel
                }
                session.scheduleSave()
            case "navigateChapter":
                if let delta = dict["delta"] as? Int {
                    if delta > 0 { session.nextPage() }
                    else if delta < 0 { session.previousPage() }
                }
            default:
                break
            }
        }

        // MARK: - Controlled Reader CSS + Pagination JS (runs in WKContentWorld.defaultClient)

        private func injectReaderController(restorePosition: Bool) {
            guard let webView else { return }
            let typo = session.typography
            let isFixed = session.metadata.format == .epubFixed
            let isContinuous = session.layout == .continuous

            let bgCSS = typo.theme == .system ? "transparent" : typo.theme.backgroundHex
            let textCSS = typo.theme == .system ? "inherit" : typo.theme.textHex
            let linkCSS = typo.theme == .system ? "inherit" : typo.theme.linkHex
            let fontCSS = typo.fontFamily.map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\", serif" } ?? "inherit"
            let alignCSS = typo.alignment.cssValue ?? "inherit"
            let hyphenCSS = typo.hyphenation ? "auto" : "none"
            let important = typo.overridePublisherStyles ? " !important" : ""

            let restoreOffset = restorePosition ? (session.currentEPUBTextOffset ?? -1) : -1
            let restoreProg = restorePosition ? session.currentEPUBProgression : 0.0
            let restoreAnchor = (restorePosition ? session.currentEPUBAnchor : nil) ?? ""

            let css: String
            if isFixed {
                css = """
                html, body {
                  margin: 0 !important;
                  padding: 0 !important;
                  width: 100vw !important;
                  height: 100vh !important;
                  overflow: auto !important;
                  display: flex !important;
                  align-items: center !important;
                  justify-content: center !important;
                  background: \(bgCSS) !important;
                }
                img, svg {
                  max-width: 100vw !important;
                  max-height: 100vh !important;
                  object-fit: contain !important;
                }
                """
            } else if isContinuous {
                css = """
                html {
                  background: \(bgCSS) !important;
                  color: \(textCSS) !important;
                }
                body {
                  margin: \(Int(typo.verticalMargin))px auto !important;
                  padding: 0 \(Int(typo.horizontalMargin))px !important;
                  max-width: \(Int(typo.maxColumnWidth))px !important;
                  background: \(bgCSS) !important;
                  color: \(textCSS)\(important);
                  font-family: \(fontCSS)\(important);
                  font-size: \(Int(typo.fontSize))px\(important);
                  line-height: \(typo.lineHeight)\(important);
                  text-align: \(alignCSS)\(important);
                  hyphens: \(hyphenCSS)\(important);
                  -webkit-hyphens: \(hyphenCSS)\(important);
                }
                p { margin-bottom: \(Int(typo.paragraphSpacing))px\(important); }
                a { color: \(linkCSS) !important; }
                img, svg { max-width: 100% !important; height: auto !important; }
                """
            } else {
                let colCount = typo.twoColumnPaginated ? 2 : 1
                css = """
                html {
                  height: 100vh !important;
                  width: 100vw !important;
                  overflow: hidden !important;
                  background: \(bgCSS) !important;
                  color: \(textCSS) !important;
                }
                body {
                  box-sizing: border-box !important;
                  height: 100vh !important;
                  margin: 0 !important;
                  padding: \(Int(typo.verticalMargin))px \(Int(typo.horizontalMargin))px !important;
                  column-count: \(colCount) !important;
                  column-gap: \(Int(typo.horizontalMargin * 1.2))px !important;
                  column-fill: auto !important;
                  max-width: none !important;
                  background: \(bgCSS) !important;
                  color: \(textCSS)\(important);
                  font-family: \(fontCSS)\(important);
                  font-size: \(Int(typo.fontSize))px\(important);
                  line-height: \(typo.lineHeight)\(important);
                  text-align: \(alignCSS)\(important);
                  hyphens: \(hyphenCSS)\(important);
                  -webkit-hyphens: \(hyphenCSS)\(important);
                }
                p { margin-bottom: \(Int(typo.paragraphSpacing))px\(important); }
                a { color: \(linkCSS) !important; }
                img, svg { max-width: 100% !important; max-height: calc(100vh - \(Int(typo.verticalMargin * 2))px) !important; height: auto !important; break-inside: avoid !important; }
                """
            }

            let escapedCSS = css
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "`", with: "\\`")
                .replacingOccurrences(of: "\n", with: "\\n")

            let escapedAnchor = restoreAnchor
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")

            let js = """
            (function() {
              var styleId = 'fastread-reader-style';
              var styleEl = document.getElementById(styleId);
              if (!styleEl) {
                styleEl = document.createElement('style');
                styleEl.id = styleId;
                (document.head || document.documentElement).appendChild(styleEl);
              }
              styleEl.textContent = `\(escapedCSS)`;

              var isFixed = \(isFixed ? "true" : "false");
              var isContinuous = \(isContinuous ? "true" : "false");
              if (isFixed) { return; }

              function computeTextOffset() {
                try {
                  var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                  var total = 0;
                  var node;
                  while ((node = walker.nextNode())) {
                    if (!node.nodeValue || !node.nodeValue.trim()) continue;
                    var range = document.createRange();
                    range.selectNodeContents(node);
                    var rect = range.getBoundingClientRect();
                    if (isContinuous) {
                      if (rect.bottom >= 0) { return total; }
                    } else {
                      if (rect.right >= 0 && rect.left < window.innerWidth) { return total; }
                    }
                    total += node.nodeValue.length;
                  }
                  return 0;
                } catch (e) { return 0; }
              }

              function scrollToTextOffset(targetOffset) {
                if (targetOffset < 0) return false;
                var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                var total = 0;
                var node;
                while ((node = walker.nextNode())) {
                  var len = node.nodeValue ? node.nodeValue.length : 0;
                  if (total + len >= targetOffset) {
                    var range = document.createRange();
                    var localOff = Math.max(0, Math.min(len, targetOffset - total));
                    range.setStart(node, localOff);
                    range.setEnd(node, localOff);
                    var rect = range.getBoundingClientRect();
                    if (isContinuous) {
                      window.scrollTo(0, Math.max(0, window.scrollY + rect.top - 24));
                    } else {
                      var pageW = window.innerWidth || 1;
                      var absLeft = window.scrollX + rect.left;
                      var pageIdx = Math.max(0, Math.floor(absLeft / pageW));
                      window.scrollTo(pageIdx * pageW, 0);
                    }
                    return true;
                  }
                  total += len;
                }
                return false;
              }

              function reportPosition() {
                var prog = 0;
                var label = '';
                if (isContinuous) {
                  var maxY = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
                  prog = Math.min(1, Math.max(0, window.scrollY / maxY));
                } else {
                  var pageW = Math.max(1, window.innerWidth);
                  var totalPages = Math.max(1, Math.ceil(document.documentElement.scrollWidth / pageW));
                  var currentPage = Math.min(totalPages - 1, Math.max(0, Math.round(window.scrollX / pageW)));
                  prog = totalPages <= 1 ? 0 : currentPage / (totalPages - 1);
                  label = 'Page ' + (currentPage + 1) + '/' + totalPages;
                }
                window.webkit.messageHandlers.fastreadBridge.postMessage({
                  event: 'positionChanged',
                  progression: prog,
                  textOffset: computeTextOffset(),
                  pageLabel: label
                });
              }

              if (!window.__fastreadInstalled) {
                window.__fastreadInstalled = true;
                var scrollTimer = null;
                window.addEventListener('scroll', function() {
                  clearTimeout(scrollTimer);
                  scrollTimer = setTimeout(reportPosition, 120);
                }, { passive: true });
                window.addEventListener('resize', function() {
                  var off = computeTextOffset();
                  setTimeout(function() {
                    scrollToTextOffset(off);
                    reportPosition();
                  }, 60);
                });
                window.addEventListener('keydown', function(ev) {
                  if (isContinuous) return;
                  var pageW = Math.max(1, window.innerWidth);
                  if (ev.key === 'ArrowRight' || ev.key === ' ') {
                    ev.preventDefault();
                    if (window.scrollX + pageW < document.documentElement.scrollWidth - 4) {
                      window.scrollBy(pageW, 0);
                    } else {
                      window.webkit.messageHandlers.fastreadBridge.postMessage({ event: 'navigateChapter', delta: 1 });
                    }
                  } else if (ev.key === 'ArrowLeft') {
                    ev.preventDefault();
                    if (window.scrollX > 4) {
                      window.scrollBy(-pageW, 0);
                    } else {
                      window.webkit.messageHandlers.fastreadBridge.postMessage({ event: 'navigateChapter', delta: -1 });
                    }
                  }
                });
              }

              requestAnimationFrame(function() {
                var anchor = "\(escapedAnchor)";
                var targetOffset = \(restoreOffset);
                var targetProg = \(restoreProg);
                if (anchor) {
                  var el = document.getElementById(anchor);
                  if (el) { el.scrollIntoView(); reportPosition(); return; }
                }
                if (targetOffset >= 0 && scrollToTextOffset(targetOffset)) {
                  reportPosition();
                  return;
                }
                if (targetProg > 0) {
                  if (isContinuous) {
                    var maxY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
                    window.scrollTo(0, maxY * targetProg);
                  } else {
                    var pageW = Math.max(1, window.innerWidth);
                    var totalPages = Math.max(1, Math.ceil(document.documentElement.scrollWidth / pageW));
                    var p = Math.round(targetProg * (totalPages - 1));
                    window.scrollTo(p * pageW, 0);
                  }
                }
                reportPosition();
              });
            })();
            """

            webView.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
}
