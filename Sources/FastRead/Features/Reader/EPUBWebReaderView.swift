@preconcurrency import AppKit
import FastReadCore
import SwiftUI
@preconcurrency import WebKit

@MainActor
final class FastReadURLSchemeHandler: NSObject, WKURLSchemeHandler {
    private let epubEngine: EPUBDocumentEngine
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(epubEngine: EPUBDocumentEngine) {
        self.epubEngine = epubEngine
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, let resource = EPUBResourceURL.resolve(url) else {
            urlSchemeTask.didFailWithError(DocumentError.missingResource("Invalid EPUB resource URL"))
            return
        }

        activeTasks[taskID] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (data, mime) = try await self.epubEngine.webResource(at: resource.archivePath)
                guard !Task.isCancelled, self.activeTasks.removeValue(forKey: taskID) != nil else {
                    return
                }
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
                guard !Task.isCancelled, self.activeTasks.removeValue(forKey: taskID) != nil else {
                    return
                }
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: taskID)?.cancel()
    }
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
        config.setURLSchemeHandler(schemeHandler, forURLScheme: EPUBResourceURL.scheme)
        config.userContentController = controller
        config.preferences.isElementFullscreenEnabled = false
        // Disable all ebook-originating JavaScript; our reader controller runs strictly in WKContentWorld.defaultClient.
        config.defaultWebpagePreferences.allowsContentJavaScript = false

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

        // Register intra-chapter pagination/scroll handler for arrow keys & spacebar
        session.epubWebStepHandler = { [weak coordinator = context.coordinator] delta in
            coordinator?.stepInDocument(delta: delta) ?? false
        }

        // Compile content rule list blocking ALL non-fastread requests BEFORE loading any content
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "FastReadOfflineBlocklistV2",
            encodedContentRuleList: EPUBSanitizer.offlineContentRuleListJSON
        ) { ruleList, error in
            Task { @MainActor in
                if let ruleList {
                    controller.add(ruleList)
                    context.coordinator.isContentRuleListInstalled = true
                    context.coordinator.syncNavigationAndAppearance(forceLoad: true)
                } else {
                    context.coordinator.session.errorBannerMessage =
                        "Unable to enable offline EPUB security filter: \(error?.localizedDescription ?? "Unknown error")"
                }
            }
        }

        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        // Touch observed properties so SwiftUI always tracks changes
        _ = session.navigationRequestID
        _ = session.currentEPUBSpineIndex
        _ = session.currentPageIndex
        _ = session.typography
        _ = session.layout

        context.coordinator.session = session
        context.coordinator.syncNavigationAndAppearance(forceLoad: false)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.session.epubWebStepHandler = nil
        coordinator.session.captureWebSnapshotHandler = nil
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "fastreadBridge", contentWorld: .defaultClient)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var session: ReaderSession
        let epubEngine: EPUBDocumentEngine
        weak var webView: WKWebView?

        var isContentRuleListInstalled = false
        private var loadedSpineIndex: Int?
        private var pendingNavigation: WKNavigation?
        private var lastHandledNavigationRequestID: UInt64 = 0
        private var lastTypography: TypographySettings?
        private var lastLayout: ReadingLayout?
        private var isDocumentReady = false

        init(session: ReaderSession, epubEngine: EPUBDocumentEngine) {
            self.session = session
            self.epubEngine = epubEngine
        }

        func syncNavigationAndAppearance(forceLoad: Bool) {
            guard isContentRuleListInstalled, let webView else { return }
            let targetIndex = session.activePageIndex
            let hasNewRequest = session.navigationRequestID != lastHandledNavigationRequestID

            if forceLoad || loadedSpineIndex != targetIndex || (hasNewRequest && pendingNavigation == nil && !isDocumentReady) {
                guard let href = epubEngine.spineHref(at: targetIndex),
                      let url = EPUBResourceURL.make(archivePath: href) else { return }
                loadedSpineIndex = targetIndex
                lastHandledNavigationRequestID = session.navigationRequestID
                isDocumentReady = false
                pendingNavigation = webView.load(URLRequest(url: url))
                return
            }

            guard isDocumentReady else { return }
            lastHandledNavigationRequestID = session.navigationRequestID
            if session.typography != lastTypography || session.layout != lastLayout {
                injectReaderController(preferTextOffset: !hasNewRequest)
            } else if hasNewRequest {
                webView.callAsyncJavaScript(
                    "window.__fastreadScrollTo(target);",
                    arguments: ["target": scrollTarget(preferTextOffset: false)],
                    in: nil, in: .defaultClient, completionHandler: nil
                )
            }
        }

        func stepInDocument(delta: Int) -> Bool {
            guard session.metadata.format == .epubReflowable, isDocumentReady, let webView else {
                return false
            }
            webView.callAsyncJavaScript(
                "window.__fastreadStep(delta);", arguments: ["delta": delta],
                in: nil, in: .defaultClient, completionHandler: nil
            )
            return true
        }

        private func scrollTarget(preferTextOffset: Bool) -> [String: Any] {
            let match = session.presentedSearchResult?.epubMatch
            return [
                "navigationID": String(session.navigationRequestID),
                "anchor": session.currentEPUBAnchor ?? "",
                "offset": session.currentEPUBTextOffset ?? -1,
                "progression": session.currentEPUBProgression,
                "matchText": match?.text ?? "",
                "matchOccurrence": match?.occurrence ?? 0,
                "preferTextOffset": preferTextOffset
            ]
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

            if let resource = EPUBResourceURL.resolve(url) {
                if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame?.isMainFrame != false {
                    if session.followEPUBLink(to: resource.archivePath, anchor: resource.fragment) {
                        decisionHandler(.cancel)
                        return
                    }
                    isDocumentReady = false
                    pendingNavigation = nil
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
            if let pendingNavigation, navigation !== pendingNavigation { return }
            pendingNavigation = nil
            guard let url = webView.url, let resource = EPUBResourceURL.resolve(url),
                  loadedSpineIndex == session.activePageIndex,
                  resource.archivePath == epubEngine.spineHref(at: session.activePageIndex) else { return }
            isDocumentReady = true
            lastHandledNavigationRequestID = session.navigationRequestID
            injectReaderController(preferTextOffset: false)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            reportNavigationError(navigation, error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            reportNavigationError(navigation, error)
        }

        private func reportNavigationError(_ navigation: WKNavigation?, _ error: any Error) {
            guard let pendingNavigation, navigation === pendingNavigation else { return }
            self.pendingNavigation = nil
            session.errorBannerMessage = error.localizedDescription
        }

        // MARK: - WKScriptMessageHandler (WKContentWorld.defaultClient)

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "fastreadBridge", message.frameInfo.isMainFrame,
                  isDocumentReady, let loadedSpineIndex, loadedSpineIndex == session.activePageIndex,
                  let dict = message.body as? [String: Any],
                  let idString = dict["navigationID"] as? String, let requestID = UInt64(idString),
                  requestID == session.navigationRequestID,
                  let event = dict["event"] as? String else { return }

            switch event {
            case "positionChanged":
                session.updateEPUBPosition(
                    spineIndex: loadedSpineIndex, requestID: requestID,
                    progression: dict["progression"] as? Double ?? 0,
                    textOffset: dict["textOffset"] as? Int,
                    pageLabel: dict["pageLabel"] as? String ?? ""
                )
            case "navigateChapter":
                if let delta = dict["delta"] as? Int {
                    if delta > 0 { session.nextChapter() }
                    else if delta < 0 { session.previousChapter(goToEnd: true) }
                }
            default:
                break
            }
        }

        // MARK: - Controlled Reader CSS + Pagination JS (runs in WKContentWorld.defaultClient)

        private func injectReaderController(preferTextOffset: Bool) {
            guard let webView else { return }
            let typo = session.typography
            let isFixed = session.metadata.format == .epubFixed
            let isContinuous = session.layout == .continuous
            lastTypography = typo
            lastLayout = session.layout

            let bgCSS = typo.theme == .system ? "transparent" : typo.theme.backgroundHex
            let textCSS = typo.theme == .system ? "inherit" : typo.theme.textHex
            let linkCSS = typo.theme == .system ? "inherit" : typo.theme.linkHex
            let fontCSS = typo.fontFamily.map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\", serif" } ?? "inherit"
            let alignCSS = typo.alignment.cssValue ?? "inherit"
            let hyphenCSS = typo.hyphenation ? "auto" : "none"
            let important = typo.overridePublisherStyles ? " !important" : ""

            let css: String
            if isFixed {
                css = """
                :where(html, body) { margin: 0; background: \(bgCSS); }
                :where(img, svg) { max-width: 100vw; max-height: 100vh; object-fit: contain; }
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

            let js = #"""
            const root = document.documentElement;
            let style = window.__fastreadReaderStyle;
            if (!style) {
              style = document.createElementNS(root.namespaceURI, 'style');
              (document.head || root).appendChild(style);
              window.__fastreadReaderStyle = style;
            }
            style.textContent = css;
            window.__fastreadIsContinuous = isContinuous;

            function textWalker() {
              return document.createTreeWalker(document.body || root, NodeFilter.SHOW_TEXT, {
                acceptNode(node) {
                  return node.data.trim() && !node.parentElement?.closest('style, script, template, title')
                    ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
                }
              });
            }

            function scrollToRange(node, offset) {
              const range = document.createRange();
              // A one-character range has geometry even when WebKit returns no rect for a collapsed range.
              range.setStart(node, Math.min(offset, node.length - 1));
              range.setEnd(node, Math.min(offset + 1, node.length));
              const rect = range.getBoundingClientRect();
              if (isFixed || window.__fastreadIsContinuous) {
                window.scrollTo(isFixed ? Math.max(0, window.scrollX + rect.left - 24) : 0,
                                Math.max(0, window.scrollY + rect.top - 24));
              } else {
                const width = Math.max(1, window.innerWidth);
                const page = Math.max(0, Math.floor((window.scrollX + rect.left) / width));
                window.scrollTo(page * width, 0);
              }
            }

            function computeTextOffset() {
              const walker = textWalker();
              const range = document.createRange();
              let total = 0;
              let node;
              while ((node = walker.nextNode())) {
                range.selectNodeContents(node);
                const rect = range.getBoundingClientRect();
                const visible = window.__fastreadIsContinuous
                  ? rect.bottom > 0 && rect.top < window.innerHeight
                  : rect.right > 0 && rect.left < window.innerWidth;
                if (visible) return total;
                total += node.length;
              }
              return null;
            }

            function scrollToTextOffset(offset) {
              if (offset < 0) return false;
              const walker = textWalker();
              let node;
              while ((node = walker.nextNode())) {
                if (offset < node.length) {
                  scrollToRange(node, offset);
                  return true;
                }
                offset -= node.length;
              }
              return false;
            }

            function scrollToMatch(needle, occurrence) {
              const walker = textWalker();
              const parts = [];
              const runs = [];
              let length = 0;
              let node;
              while ((node = walker.nextNode())) {
                const part = node.data.trim().replace(/\s+/g, ' ');
                if (parts.length > 0) length += 1;
                runs.push({ node, start: length, end: length + part.length });
                parts.push(part);
                length += part.length;
              }

              const plain = parts.join(' ');
              let index = 0;
              for (let match = 0; match <= occurrence; match++) {
                index = plain.indexOf(needle, index);
                if (index < 0) return false;
                if (match < occurrence) index += needle.length;
              }

              const run = runs.find(run => run.start <= index && index < run.end);
              if (!run) return false;
              let remaining = index - run.start;
              for (const word of run.node.data.matchAll(/\S+/g)) {
                if (remaining <= word[0].length) {
                  scrollToRange(run.node, word.index + remaining);
                  return true;
                }
                remaining -= word[0].length + 1;
              }
              return false;
            }

            function post(event) {
              const navigationID = window.__fastreadNavigationID;
              if (navigationID === undefined) return;
              window.webkit.messageHandlers.fastreadBridge.postMessage({ ...event, navigationID });
            }

            function reportPosition() {
              let progression = 0;
              let pageLabel = '';
              if (window.__fastreadIsContinuous) {
                const maxY = Math.max(1, root.scrollHeight - window.innerHeight);
                progression = Math.min(1, Math.max(0, window.scrollY / maxY));
              } else if (!isFixed) {
                const width = Math.max(1, window.innerWidth);
                const totalPages = Math.max(1, Math.ceil(root.scrollWidth / width));
                const page = Math.min(totalPages - 1, Math.max(0, Math.round(window.scrollX / width)));
                progression = totalPages <= 1 ? 0 : page / (totalPages - 1);
                pageLabel = 'Page ' + (page + 1) + '/' + totalPages;
              }
              post({ event: 'positionChanged', progression, pageLabel, textOffset: isFixed ? null : computeTextOffset() });
            }

            function scrollToAnchor(anchor) {
              if (!anchor) return false;
              const element = document.getElementById(anchor) ||
                document.querySelector('[name="' + CSS.escape(anchor) + '"]');
              if (!element) return false;
              if (isFixed || window.__fastreadIsContinuous) {
                element.scrollIntoView();
              } else {
                const width = Math.max(1, window.innerWidth);
                const left = window.scrollX + element.getBoundingClientRect().left;
                window.scrollTo(Math.max(0, Math.floor(left / width)) * width, 0);
              }
              return true;
            }

            function scrollToProgression(progression) {
              if (isFixed) {
                window.scrollTo(0, 0);
              } else if (window.__fastreadIsContinuous) {
                const maxY = Math.max(0, root.scrollHeight - window.innerHeight);
                window.scrollTo(0, maxY * progression);
              } else {
                const width = Math.max(1, window.innerWidth);
                const lastPage = Math.max(0, Math.ceil(root.scrollWidth / width) - 1);
                window.scrollTo(Math.round(progression * lastPage) * width, 0);
              }
            }

            function scrollToTarget(position) {
              const progression = position.progression ?? 0;
              const useOffset = (position.preferTextOffset || progression === 0) && position.offset >= 0;
              const scrolled = scrollToAnchor(position.anchor) ||
                (position.matchText && scrollToMatch(position.matchText, position.matchOccurrence)) ||
                (useOffset && scrollToTextOffset(position.offset));
              if (!scrolled) scrollToProgression(progression);
              window.__fastreadNavigationID = position.navigationID;
              reportPosition();
            }

            function step(delta) {
              const continuous = window.__fastreadIsContinuous;
              const end = continuous
                ? window.scrollY + window.innerHeight >= root.scrollHeight - 4
                : window.scrollX + window.innerWidth >= root.scrollWidth - 4;
              const origin = continuous ? window.scrollY : window.scrollX;
              if ((delta > 0 && end) || (delta < 0 && origin <= 4)) {
                post({ event: 'navigateChapter', delta });
              } else if (continuous) {
                window.scrollBy(0, delta * Math.max(120, Math.round(window.innerHeight * 0.85)));
              } else {
                window.scrollBy(delta * Math.max(1, window.innerWidth), 0);
              }
              reportPosition();
            }

            window.__fastreadReportPosition = reportPosition;
            window.__fastreadScrollTo = scrollToTarget;
            window.__fastreadStep = step;

            if (!isFixed && !window.__fastreadInstalled) {
              window.__fastreadInstalled = true;
              let scrollTimer;
              window.addEventListener('scroll', () => {
                clearTimeout(scrollTimer);
                scrollTimer = setTimeout(() => window.__fastreadReportPosition(), 120);
              }, { passive: true });
              window.addEventListener('resize', () => window.__fastreadReportPosition());
              window.addEventListener('keydown', event => {
                if (window.__fastreadIsContinuous) return;
                if (event.key === 'ArrowRight' || (event.key === ' ' && !event.shiftKey)) {
                  event.preventDefault();
                  window.__fastreadStep(1);
                } else if (event.key === 'ArrowLeft' || (event.key === ' ' && event.shiftKey)) {
                  event.preventDefault();
                  window.__fastreadStep(-1);
                }
              });
            }
            scrollToTarget(target);
            """#
            webView.callAsyncJavaScript(
                js,
                arguments: [
                    "css": css, "isFixed": isFixed, "isContinuous": isContinuous,
                    "target": scrollTarget(preferTextOffset: preferTextOffset)
                ],
                in: nil, in: .defaultClient, completionHandler: nil
            )
        }
    }
}
