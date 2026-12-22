@preconcurrency import AppKit
import FastReadCore
import SwiftUI
@preconcurrency import WebKit

final class FastReadWKWebView: WKWebView {
    var onContextMenuHighlight: ((_ withNote: Bool) -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let highlightItem = NSMenuItem(title: "Highlight Selection", action: #selector(handleHighlightAction(_:)), keyEquivalent: "")
        highlightItem.target = self
        let noteItem = NSMenuItem(title: "Add Note for Selection…", action: #selector(handleAddNoteAction(_:)), keyEquivalent: "")
        noteItem.target = self
        menu.insertItem(NSMenuItem.separator(), at: 0)
        menu.insertItem(noteItem, at: 0)
        menu.insertItem(highlightItem, at: 0)
    }

    @objc private func handleHighlightAction(_ sender: Any?) {
        onContextMenuHighlight?(false)
    }

    @objc private func handleAddNoteAction(_ sender: Any?) {
        onContextMenuHighlight?(true)
    }
}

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
                let response: URLResponse
                let baseMIME = EPUBSanitizer.baseMIMEType(mime)
                let encoding = (baseMIME.contains("html") || baseMIME.contains("css") || baseMIME.contains("xml")) ? "utf-8" : nil
                let contentType = encoding.map { "\(baseMIME); charset=\($0)" } ?? mime
                if let httpResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": contentType,
                        "Content-Length": "\(data.count)",
                        "X-Content-Type-Options": "nosniff",
                        "Content-Security-Policy": "default-src fastread:; script-src 'none'; object-src 'none'; style-src fastread: 'unsafe-inline'; img-src fastread: data:; font-src fastread: data:; frame-src 'none'; base-uri 'none';"
                    ]
                ) {
                    response = httpResponse
                } else {
                    response = URLResponse(
                        url: url,
                        mimeType: mime,
                        expectedContentLength: data.count,
                        textEncodingName: encoding
                    )
                }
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

final class EPUBWebCanvas: NSView {
    private final class FrameCover: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    let webViews: [FastReadWKWebView]
    private(set) var displayedWebView: FastReadWKWebView?
    private let frameCover = FrameCover()
    var onBoundsBecameNonZero: (() -> Void)?
    private var hadNonZeroBounds = false

    init(configuration: WKWebViewConfiguration) {
        webViews = [
            FastReadWKWebView(frame: .zero, configuration: configuration),
            FastReadWKWebView(frame: .zero, configuration: configuration)
        ]
        super.init(frame: .zero)

        for webView in webViews {
            webView.isHidden = true
            webView.setAccessibilityHidden(true)
            fillCanvas(with: webView)
        }
        frameCover.wantsLayer = true
        frameCover.imageScaling = .scaleAxesIndependently
        frameCover.setAccessibilityElement(false)
        fillCanvas(with: frameCover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var stagingWebView: FastReadWKWebView {
        displayedWebView === webViews[0] ? webViews[1] : webViews[0]
    }

    func setBackgroundColor(_ color: NSColor) {
        frameCover.layer?.backgroundColor = color.cgColor
        for webView in webViews { webView.underPageBackgroundColor = color }
    }

    func beginStaging() {
        if let displayedWebView {
            addSubview(stagingWebView, positioned: .below, relativeTo: displayedWebView)
        }
        stagingWebView.isHidden = false
    }

    func display(_ webView: FastReadWKWebView, frame: NSImage) {
        let previous = displayedWebView
        // The first visible frame uses the pixels WebKit has already rendered.
        frameCover.image = frame
        frameCover.isHidden = false
        displayedWebView = webView
        webView.setAccessibilityHidden(false)
        previous?.setAccessibilityHidden(true)
        if let previous, let window, let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: previous) {
            window.makeFirstResponder(webView)
        }
        previous?.isHidden = true
    }

    func removeCover(for frame: NSImage) {
        guard frameCover.image === frame else { return }
        frameCover.isHidden = true
        frameCover.image = nil
    }

    override func layout() {
        super.layout()
        notifyBoundsIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        notifyBoundsIfNeeded()
    }

    private func notifyBoundsIfNeeded() {
        let isNonZero = bounds.width > 0 && bounds.height > 0
        if isNonZero && !hadNonZeroBounds {
            hadNonZeroBounds = true
            onBoundsBecameNonZero?()
        } else if !isNonZero {
            hadNonZeroBounds = false
        }
    }

    private func fillCanvas(with view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

struct EPUBWebReaderView: NSViewRepresentable {
    @Bindable var session: ReaderSession
    let epubEngine: EPUBDocumentEngine
    let palette: EPUBReaderPalette
    var onRequestHighlight: ((_ withNote: Bool) -> Void)?

    private var presentation: EPUBReaderPresentation {
        EPUBReaderPresentation(
            typography: session.typography,
            palette: palette,
            layout: session.layout,
            isFixed: epubEngine.isFixedLayout
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, epubEngine: epubEngine, presentation: presentation)
    }

    func makeNSView(context: Context) -> EPUBWebCanvas {
        let coordinator = context.coordinator
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let controller = WKUserContentController()
        controller.add(coordinator, contentWorld: .defaultClient, name: "fastreadBridge")

        let schemeHandler = FastReadURLSchemeHandler(epubEngine: epubEngine)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: EPUBResourceURL.scheme)
        config.userContentController = controller
        config.preferences.isElementFullscreenEnabled = false
        config.defaultWebpagePreferences.allowsContentJavaScript = false

        let canvas = EPUBWebCanvas(configuration: config)
        coordinator.canvas = canvas
        canvas.onBoundsBecameNonZero = { [weak coordinator] in
            coordinator?.handleBoundsBecameNonZero()
        }
        canvas.setBackgroundColor(presentation.palette.backgroundColor)
        for webView in canvas.webViews {
            webView.navigationDelegate = coordinator
            webView.onContextMenuHighlight = { withNote in
                onRequestHighlight?(withNote)
            }
        }

        session.captureWebSnapshotHandler = { [weak coordinator] in
            guard let coordinator else { throw DocumentError.exportFailed("Web reader view is not active") }
            return try await coordinator.captureRenderedPage()
        }
        session.captureEPUBSelectionHandler = { [weak coordinator] in
            await coordinator?.captureSelection()
        }
        session.openSupplementalEPUBResourceHandler = { [weak coordinator] href, fragment in
            coordinator?.openSupplementalResource(href: href, fragment: fragment) ?? false
        }
        session.clearEPUBSearchHighlightHandler = { [weak coordinator] in
            coordinator?.canvas?.displayedWebView?.callAsyncJavaScript(
                "window.fastreadReader?.clearSearchHighlight();", arguments: [:],
                in: nil, in: .defaultClient, completionHandler: nil
            )
        }
        session.epubWebStepHandler = { [weak coordinator] delta in
            coordinator?.stepInDocument(delta: delta, byPage: true) ?? false
        }
        session.registerContinuousKeyboardScrollHandler(ownerID: coordinator.keyboardOwnerID) { [weak coordinator] delta, byPage in
            coordinator?.stepInDocument(delta: delta, byPage: byPage) ?? false
        }

        // Reuse the compiled offline rule list when already cached by WebKit.
        let ruleListID = "FastReadOfflineBlocklistV2"
        if let store = WKContentRuleListStore.default() {
            Task { @MainActor [weak coordinator] in
                guard let coordinator, coordinator.canvas != nil else { return }
                if let existing = try? await store.contentRuleList(forIdentifier: ruleListID) {
                    controller.add(existing)
                    coordinator.isContentRuleListInstalled = true
                    coordinator.syncNavigationAndAppearance()
                    return
                }
                do {
                    let ruleList = try await store.compileContentRuleList(
                        forIdentifier: ruleListID,
                        encodedContentRuleList: EPUBSanitizer.offlineContentRuleListJSON
                    )
                    guard coordinator.canvas != nil else { return }
                    if let ruleList {
                        controller.add(ruleList)
                        coordinator.isContentRuleListInstalled = true
                        coordinator.syncNavigationAndAppearance()
                    }
                } catch {
                    guard coordinator.canvas != nil else { return }
                    coordinator.session.errorBannerMessage =
                        "Unable to enable offline EPUB security filter: \(error.localizedDescription)"
                }
            }
        } else {
            coordinator.session.errorBannerMessage = "Unable to access WebKit content rule store for offline EPUB filtering."
        }

        return canvas
    }

    func updateNSView(_ canvas: EPUBWebCanvas, context: Context) {
        _ = session.navigationRequestID
        _ = session.activePageIndex
        _ = session.annotations

        let nextPresentation = presentation
        let coordinator = context.coordinator
        for webView in canvas.webViews {
            webView.onContextMenuHighlight = { withNote in
                onRequestHighlight?(withNote)
            }
        }
        if coordinator.presentation.palette != nextPresentation.palette {
            canvas.setBackgroundColor(nextPresentation.palette.backgroundColor)
        }
        coordinator.presentation = nextPresentation
        coordinator.syncNavigationAndAppearance()
        coordinator.syncAnnotations()
    }

    static func dismantleNSView(_ canvas: EPUBWebCanvas, coordinator: Coordinator) {
        coordinator.session.epubWebStepHandler = nil
        coordinator.session.openSupplementalEPUBResourceHandler = nil
        coordinator.session.clearEPUBSearchHighlightHandler = nil
        coordinator.session.isDisplayingSupplementalEPUBPage = false
        coordinator.session.unregisterContinuousKeyboardScrollHandler(ownerID: coordinator.keyboardOwnerID)
        coordinator.session.captureWebSnapshotHandler = nil
        coordinator.session.captureEPUBSelectionHandler = nil
        coordinator.cancelPendingPage()
        coordinator.canvas = nil
        for webView in canvas.webViews {
            webView.navigationDelegate = nil
            webView.onContextMenuHighlight = nil
            webView.stopLoading()
        }
        canvas.webViews[0].configuration.userContentController
            .removeScriptMessageHandler(forName: "fastreadBridge", contentWorld: .defaultClient)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private struct PendingPage {
            let navigation: WKNavigation
            let spineIndex: Int?
            let anchor: String?
            let requestID: UInt64

            func targets(index: Int, requestID: UInt64) -> Bool {
                if let spineIndex { return spineIndex == index }
                return self.requestID == requestID
            }
        }

        let session: ReaderSession
        let epubEngine: EPUBDocumentEngine
        let keyboardOwnerID = UUID()
        weak var canvas: EPUBWebCanvas?
        var presentation: EPUBReaderPresentation

        var isContentRuleListInstalled = false
        private var needsRetryOnValidBounds = false
        private var pendingPage: PendingPage?
        private var preparation: Task<Void, Never>?
        private var displayedSpineIndex: Int?
        private var failedRequestID: UInt64?
        private var lastHandledNavigationRequestID: UInt64?
        private var lastPresentation: EPUBReaderPresentation?
        private var lastSyncedAnnotationsFingerprint: String?

        init(session: ReaderSession, epubEngine: EPUBDocumentEngine, presentation: EPUBReaderPresentation) {
            self.session = session
            self.epubEngine = epubEngine
            self.presentation = presentation
        }

        func handleBoundsBecameNonZero() {
            guard needsRetryOnValidBounds else { return }
            needsRetryOnValidBounds = false
            syncNavigationAndAppearance()
        }

        func syncNavigationAndAppearance() {
            guard isContentRuleListInstalled, let canvas else { return }
            let targetIndex = session.activePageIndex
            let requestID = session.navigationRequestID
            let hasNewRequest = requestID != lastHandledNavigationRequestID

            if let pendingPage {
                if pendingPage.targets(index: targetIndex, requestID: requestID) { return }
                cancelPendingPage()
            }

            guard let webView = canvas.displayedWebView, displayedSpineIndex == targetIndex else {
                if canvas.displayedWebView != nil, displayedSpineIndex == nil, !hasNewRequest {
                    if let webView = canvas.displayedWebView, presentation != lastPresentation {
                        lastPresentation = presentation
                        webView.callAsyncJavaScript(
                            "window.fastreadReader?.configure(settings, null);",
                            arguments: ["settings": supplementalSettings(presentation)],
                            in: nil, in: .defaultClient, completionHandler: nil
                        )
                    }
                    return
                }
                guard failedRequestID != requestID,
                      let href = epubEngine.spineHref(at: targetIndex),
                      let url = EPUBResourceURL.make(archivePath: href) else { return }
                needsRetryOnValidBounds = false
                loadPage(at: url, spineIndex: targetIndex)
                return
            }

            lastHandledNavigationRequestID = requestID
            if presentation != lastPresentation {
                lastPresentation = presentation
                webView.callAsyncJavaScript(
                    "window.fastreadReader.configure(settings, target);",
                    arguments: ["settings": presentation.settings, "target": hasNewRequest ? scrollTarget() : NSNull()],
                    in: nil, in: .defaultClient, completionHandler: nil
                )
            } else if hasNewRequest {
                webView.callAsyncJavaScript(
                    "window.fastreadReader.navigate(target);",
                    arguments: ["target": scrollTarget()],
                    in: nil, in: .defaultClient, completionHandler: nil
                )
            }
        }

        func syncAnnotations(force: Bool = false) {
            guard let webView = canvas?.displayedWebView,
                  let displayedSpineIndex,
                  let href = epubEngine.spineHref(at: displayedSpineIndex) else { return }

            let chapterAnnotations = session.annotations.filter { item in
                if case .epub(let h, _, _, _) = item.locator {
                    return h == href
                }
                return false
            }
            let fingerprint = "\(href)|" + chapterAnnotations.map {
                "\($0.id.uuidString):\($0.color.rawValue):\($0.textOffset ?? -1):\($0.textLength ?? -1):\($0.quote.count)"
            }.joined(separator: ",")
            if !force && fingerprint == lastSyncedAnnotationsFingerprint {
                return
            }
            lastSyncedAnnotationsFingerprint = fingerprint

            let payload: [[String: Any]] = chapterAnnotations.map { item in
                [
                    "quote": item.quote,
                    "color": item.color.rawValue,
                    "textOffset": item.textOffset ?? -1,
                    "textLength": item.textLength ?? item.quote.count
                ]
            }
            webView.callAsyncJavaScript(
                "window.fastreadReader?.setAnnotations(items);",
                arguments: ["items": payload],
                in: nil, in: .defaultClient, completionHandler: nil
            )
        }

        func captureSelection() async -> (quote: String, textOffset: Int?, textLength: Int?)? {
            guard let webView = canvas?.displayedWebView, displayedSpineIndex == session.activePageIndex,
                  pendingPage == nil else { return nil }
            guard let result = try? await webView.callAsyncJavaScript(
                "return window.fastreadReader?.captureSelection() ?? null;",
                arguments: [:],
                in: nil,
                contentWorld: .defaultClient
            ) as? [String: Any],
                  let quote = result["quote"] as? String, !quote.isEmpty else {
                return nil
            }
            let textOffset: Int?
            if let rawOffset = result["textOffset"] as? Int, rawOffset >= 0 {
                textOffset = rawOffset
            } else {
                textOffset = nil
            }
            let textLength = result["textLength"] as? Int
            return (quote: quote, textOffset: textOffset, textLength: textLength)
        }

        @discardableResult
        private func loadPage(at url: URL, spineIndex: Int?) -> Bool {
            guard let canvas, let navigation = canvas.stagingWebView.load(URLRequest(url: url)) else { return false }
            pendingPage = PendingPage(
                navigation: navigation, spineIndex: spineIndex, anchor: EPUBResourceURL.resolve(url)?.fragment,
                requestID: session.navigationRequestID
            )
            canvas.beginStaging()
            return true
        }

        private func supplementalSettings(_ presentation: EPUBReaderPresentation) -> [String: Any] {
            var settings = presentation.settings
            settings["mode"] = "scroll"
            return settings
        }

        func openSupplementalResource(href: String, fragment: String?) -> Bool {
            guard isContentRuleListInstalled else { return false }
            guard let resourceURL = EPUBResourceURL.make(archivePath: href),
                  var components = URLComponents(url: resourceURL, resolvingAgainstBaseURL: false) else { return false }
            components.fragment = fragment
            guard let url = components.url else { return false }
            cancelPendingPage()
            return loadPage(at: url, spineIndex: nil)
        }

        func cancelPendingPage() {
            let hadPendingPage = pendingPage != nil
            pendingPage = nil
            preparation?.cancel()
            preparation = nil
            if hadPendingPage, let webView = canvas?.stagingWebView {
                webView.isHidden = true
                webView.stopLoading()
            }
        }

        func captureRenderedPage() async throws -> CGImage {
            let requestID = session.navigationRequestID
            guard let webView = canvas?.displayedWebView, displayedSpineIndex == session.activePageIndex,
                  lastHandledNavigationRequestID == requestID else {
                throw DocumentError.exportFailed("The selected EPUB section is still loading")
            }
            let image = try await webView.takeSnapshot(configuration: nil)
            guard canvas?.displayedWebView === webView, session.navigationRequestID == requestID,
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw DocumentError.exportFailed("The selected EPUB section could not be captured")
            }
            return cgImage
        }

        func stepInDocument(delta: Int, byPage: Bool) -> Bool {
            guard !presentation.isFixed else { return false }
            if pendingPage != nil || !isContentRuleListInstalled { return true }
            guard let webView = canvas?.displayedWebView, let displayedSpineIndex else { return false }
            if displayedSpineIndex != session.activePageIndex {
                return failedRequestID != session.navigationRequestID
            }
            guard lastHandledNavigationRequestID == session.navigationRequestID else { return true }
            webView.callAsyncJavaScript(
                "await window.fastreadReader.step(delta, byPage);", arguments: ["delta": delta, "byPage": byPage],
                in: nil, in: .defaultClient, completionHandler: nil
            )
            return true
        }

        private func scrollTarget() -> [String: Any] {
            let match = session.presentedSearchResult?.epubMatch
            let textOffset = session.currentEPUBTextOffset
            return [
                "navigationID": String(session.navigationRequestID),
                "anchor": session.currentEPUBAnchor ?? "",
                "offset": textOffset ?? -1,
                "preferTextOffset": textOffset != nil,
                "progression": session.currentEPUBProgression,
                "matchText": match?.text ?? "",
                "matchOccurrence": match?.occurrence ?? 0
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

            let clickedInDisplayedPage = navigationAction.navigationType == .linkActivated &&
                webView === canvas?.displayedWebView && pendingPage == nil
            if let resource = EPUBResourceURL.resolve(url) {
                if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame?.isMainFrame != false {
                    decisionHandler(.cancel)
                    guard clickedInDisplayedPage else { return }
                    if !session.followEPUBLink(to: resource.archivePath, anchor: resource.fragment) {
                        session.errorBannerMessage = "Unable to open the EPUB link."
                    }
                    return
                }
                decisionHandler(.allow)
                return
            }

            if clickedInDisplayedPage, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                let alert = NSAlert()
                alert.messageText = "Open External Link?"
                alert.informativeText = "This link points outside the book:\n\(url.absoluteString)"
                alert.addButton(withTitle: "Open Link")
                alert.addButton(withTitle: "Cancel")
                alert.alertStyle = .informational
                if let window = canvas?.window {
                    alert.beginSheetModal(for: window) { response in
                        if response == .alertFirstButtonReturn {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let page = pendingPage, navigation === page.navigation else { return }
            preparation = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                do {
                    try await prepareAndDisplay(page, in: webView)
                } catch {
                    if !Task.isCancelled { reportNavigationError(navigation, error) }
                }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            reportNavigationError(navigation, error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            reportNavigationError(navigation, error)
        }

        private func reportNavigationError(_ navigation: WKNavigation?, _ error: any Error) {
            guard let page = pendingPage, navigation === page.navigation else { return }
            cancelPendingPage()
            guard page.targets(index: session.activePageIndex, requestID: session.navigationRequestID) else {
                syncNavigationAndAppearance()
                return
            }
            failedRequestID = session.navigationRequestID
            session.errorBannerMessage = error.localizedDescription
        }

        private func prepareAndDisplay(_ page: PendingPage, in webView: WKWebView) async throws {
            var installedPresentation: EPUBReaderPresentation?
            var attempts = 0
            var lastViewportWasZero = false
            while !Task.isCancelled, pendingPage?.navigation === page.navigation, attempts < 8 {
                attempts += 1
                let requestedPresentation = presentation
                let requestID = session.navigationRequestID
                let viewport = webView.bounds.size
                if viewport.width <= 0 || viewport.height <= 0 {
                    lastViewportWasZero = true
                    try await Task.sleep(for: .milliseconds(16))
                    continue
                }
                lastViewportWasZero = false

                var preparedFrameState: String?
                if page.spineIndex != nil {
                    let target = scrollTarget()
                    let result: Any?
                    if installedPresentation == nil {
                        result = try await webView.callAsyncJavaScript(
                            EPUBReaderScript.install,
                            arguments: [
                                "css": EPUBReaderPresentation.stylesheet,
                                "initialSettings": requestedPresentation.settings,
                                "initialTarget": target
                            ],
                            in: nil, contentWorld: .defaultClient
                        )
                    } else {
                        result = try await webView.callAsyncJavaScript(
                            """
                            window.fastreadReader.configure(settings, target);
                            return await window.fastreadReader.prepareFrame(target);
                            """,
                            arguments: ["settings": requestedPresentation.settings, "target": target],
                            in: nil, contentWorld: .defaultClient
                        )
                    }
                    installedPresentation = requestedPresentation
                    guard let state = result as? String else {
                        throw DocumentError.corruptedDocument("WebKit did not prepare a readable EPUB frame")
                    }
                    preparedFrameState = state
                } else {
                    // Non-spine internal XHTML (e.g. standalone footnotes file) still receives palette/theme styling.
                    let themeTarget: [String: Any] = [
                        "navigationID": String(requestID),
                        "anchor": page.anchor ?? "",
                        "offset": -1,
                        "preferTextOffset": false,
                        "progression": 0.0,
                        "matchText": "",
                        "matchOccurrence": 0
                    ]
                    if installedPresentation == nil {
                        _ = try await webView.callAsyncJavaScript(
                            EPUBReaderScript.install,
                            arguments: [
                                "css": EPUBReaderPresentation.stylesheet,
                                "initialSettings": supplementalSettings(requestedPresentation),
                                "initialTarget": themeTarget
                            ],
                            in: nil, contentWorld: .defaultClient
                        )
                        installedPresentation = requestedPresentation
                    } else if installedPresentation != requestedPresentation {
                        _ = try await webView.callAsyncJavaScript(
                            "window.fastreadReader.configure(settings, target); return await window.fastreadReader.prepareFrame(target);",
                            arguments: ["settings": supplementalSettings(requestedPresentation), "target": themeTarget],
                            in: nil, contentWorld: .defaultClient
                        )
                        installedPresentation = requestedPresentation
                    }
                }

                guard !Task.isCancelled, pendingPage?.navigation === page.navigation else { return }
                let frame = try await webView.takeSnapshot(configuration: nil)
                if let preparedFrameState, attempts < 8 {
                    guard !Task.isCancelled, pendingPage?.navigation === page.navigation else { return }
                    let currentFrameState = try await webView.callAsyncJavaScript(
                        "return window.fastreadReader.frameState();", arguments: [:], in: nil, contentWorld: .defaultClient
                    ) as? String
                    if preparedFrameState != currentFrameState { continue }
                }
                guard !Task.isCancelled, pendingPage?.navigation === page.navigation, let canvas else { return }

                guard page.targets(index: session.activePageIndex, requestID: session.navigationRequestID) else {
                    syncNavigationAndAppearance()
                    return
                }
                if webView.bounds.width <= 0 || webView.bounds.height <= 0 {
                    lastViewportWasZero = true
                    continue
                }
                if webView.bounds.size != viewport && attempts < 8 { continue }
                if page.spineIndex != nil, (requestID != session.navigationRequestID || requestedPresentation != presentation) && attempts < 8 {
                    continue
                }

                pendingPage = nil
                preparation = nil
                failedRequestID = nil
                displayedSpineIndex = page.spineIndex
                session.isDisplayingSupplementalEPUBPage = page.spineIndex == nil
                lastHandledNavigationRequestID = requestID
                lastPresentation = installedPresentation
                if let fastWebView = webView as? FastReadWKWebView {
                    canvas.display(fastWebView, frame: frame)
                }
                if page.spineIndex != nil {
                    webView.callAsyncJavaScript(
                        "window.fastreadReader.didBecomeVisible();",
                        arguments: [:], in: nil, in: .defaultClient, completionHandler: nil
                    )
                    syncAnnotations(force: true)
                }
                // Leave the rendered pixels in front while the live layer takes over.
                _ = try? await webView.callAsyncJavaScript(
                    "await \(EPUBReaderScript.paintPromise);", arguments: [:], in: nil, contentWorld: .defaultClient
                )
                canvas.removeCover(for: frame)
                return
            }

            // Never leave pendingPage wedged if all preparation attempts were exhausted (e.g. zero bounds).
            if pendingPage?.navigation === page.navigation {
                pendingPage = nil
                preparation = nil
                let currentSize = webView.bounds.size
                let hasValidBounds = currentSize.width > 0 && currentSize.height > 0
                if !hasValidBounds {
                    needsRetryOnValidBounds = true
                } else if lastViewportWasZero {
                    // Bounds became non-zero during the final attempt's sleep after onBoundsBecameNonZero already fired.
                    needsRetryOnValidBounds = false
                    if page.spineIndex != nil {
                        syncNavigationAndAppearance()
                    } else if let url = webView.url {
                        if let anchor = page.anchor, !anchor.isEmpty,
                           var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                           components.fragment == nil {
                            components.fragment = anchor
                            loadPage(at: components.url ?? url, spineIndex: nil)
                        } else {
                            loadPage(at: url, spineIndex: nil)
                        }
                    }
                } else {
                    failedRequestID = session.navigationRequestID
                    session.errorBannerMessage = "Unable to finish preparing this EPUB section for display."
                }
            }
        }

        // MARK: - WKScriptMessageHandler (WKContentWorld.defaultClient)

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "fastreadBridge", message.frameInfo.isMainFrame,
                  let displayedWebView = canvas?.displayedWebView, message.webView === displayedWebView,
                  let displayedSpineIndex, displayedSpineIndex == session.activePageIndex,
                  let dict = message.body as? [String: Any],
                  let idString = dict["navigationID"] as? String, let requestID = UInt64(idString),
                  requestID == session.navigationRequestID,
                  let event = dict["event"] as? String else { return }

            switch event {
            case "positionChanged":
                session.updateEPUBPosition(
                    spineIndex: displayedSpineIndex, requestID: requestID,
                    progression: dict["progression"] as? Double ?? 0,
                    textOffset: dict["textOffset"] as? Int,
                    pageLabel: dict["pageLabel"] as? String ?? "",
                    atEnd: dict["atEnd"] as? Bool ?? false
                )
            case "navigateChapter":
                if let delta = dict["delta"] as? Int {
                    if delta > 0 { session.nextChapter() }
                    else if delta < 0 { session.previousChapter(goToEnd: true) }
                }
            case "footnoteClicked":
                if let href = dict["href"] as? String,
                   let url = URL(string: href),
                   let resource = EPUBResourceURL.resolve(url) {
                    let inlineText = (dict["inlineText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let extracted: (title: String?, text: String)?
                        if let frag = resource.fragment {
                            extracted = await self.epubEngine.extractFootnoteText(archivePath: resource.archivePath, fragment: frag)
                        } else {
                            extracted = nil
                        }
                        guard self.session.navigationRequestID == requestID,
                              self.canvas?.displayedWebView === displayedWebView,
                              self.pendingPage == nil else { return }
                        if let frag = resource.fragment, let extracted {
                            self.session.presentedFootnote = FootnotePreview(
                                title: extracted.title,
                                text: extracted.text,
                                targetHref: resource.archivePath,
                                targetAnchor: frag
                            )
                        } else if !inlineText.isEmpty {
                            self.session.presentedFootnote = FootnotePreview(
                                title: nil,
                                text: inlineText,
                                targetHref: resource.archivePath,
                                targetAnchor: resource.fragment
                            )
                        } else {
                            _ = self.session.followEPUBLink(to: resource.archivePath, anchor: resource.fragment)
                        }
                    }
                }
            default:
                break
            }
        }
    }
}
