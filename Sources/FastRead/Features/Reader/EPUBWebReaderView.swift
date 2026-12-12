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

final class EPUBWebCanvas: NSView {
    private final class FrameCover: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    let webViews: [WKWebView]
    private(set) var displayedWebView: WKWebView?
    private let frameCover = FrameCover()

    init(configuration: WKWebViewConfiguration) {
        webViews = [
            WKWebView(frame: .zero, configuration: configuration),
            WKWebView(frame: .zero, configuration: configuration)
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

    var stagingWebView: WKWebView {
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

    func display(_ webView: WKWebView, frame: NSImage) {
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
        canvas.setBackgroundColor(presentation.palette.backgroundColor)
        for webView in canvas.webViews {
            webView.navigationDelegate = coordinator
        }

        session.captureWebSnapshotHandler = { [weak coordinator] in
            guard let coordinator else { throw DocumentError.exportFailed("Web reader view is not active") }
            return try await coordinator.captureRenderedPage()
        }
        session.epubWebStepHandler = { [weak coordinator] delta in
            coordinator?.stepInDocument(delta: delta, byPage: true) ?? false
        }
        session.continuousKeyboardScrollHandler = { [weak coordinator] delta, byPage in
            coordinator?.stepInDocument(delta: delta, byPage: byPage) ?? false
        }

        // Both views share this controller and load only after the offline rules are installed.
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "FastReadOfflineBlocklistV2",
            encodedContentRuleList: EPUBSanitizer.offlineContentRuleListJSON
        ) { [weak coordinator] ruleList, error in
            Task { @MainActor in
                guard let coordinator, coordinator.canvas != nil else { return }
                if let ruleList {
                    controller.add(ruleList)
                    coordinator.isContentRuleListInstalled = true
                    coordinator.syncNavigationAndAppearance()
                } else {
                    coordinator.session.errorBannerMessage =
                        "Unable to enable offline EPUB security filter: \(error?.localizedDescription ?? "Unknown error")"
                }
            }
        }

        return canvas
    }

    func updateNSView(_ canvas: EPUBWebCanvas, context: Context) {
        _ = session.navigationRequestID
        _ = session.activePageIndex

        let nextPresentation = presentation
        let coordinator = context.coordinator
        if coordinator.presentation.palette != nextPresentation.palette {
            canvas.setBackgroundColor(nextPresentation.palette.backgroundColor)
        }
        coordinator.presentation = nextPresentation
        coordinator.syncNavigationAndAppearance()
    }

    static func dismantleNSView(_ canvas: EPUBWebCanvas, coordinator: Coordinator) {
        coordinator.session.epubWebStepHandler = nil
        coordinator.session.continuousKeyboardScrollHandler = nil
        coordinator.session.captureWebSnapshotHandler = nil
        coordinator.cancelPendingPage()
        coordinator.canvas = nil
        for webView in canvas.webViews {
            webView.navigationDelegate = nil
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
            let requestID: UInt64

            func targets(index: Int, requestID: UInt64) -> Bool {
                if let spineIndex { return spineIndex == index }
                return self.requestID == requestID
            }
        }

        let session: ReaderSession
        let epubEngine: EPUBDocumentEngine
        weak var canvas: EPUBWebCanvas?
        var presentation: EPUBReaderPresentation

        var isContentRuleListInstalled = false
        private var pendingPage: PendingPage?
        private var preparation: Task<Void, Never>?
        private var displayedSpineIndex: Int?
        private var failedRequestID: UInt64?
        private var lastHandledNavigationRequestID: UInt64?
        private var lastPresentation: EPUBReaderPresentation?

        init(session: ReaderSession, epubEngine: EPUBDocumentEngine, presentation: EPUBReaderPresentation) {
            self.session = session
            self.epubEngine = epubEngine
            self.presentation = presentation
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
                if canvas.displayedWebView != nil, displayedSpineIndex == nil, !hasNewRequest { return }
                guard failedRequestID != requestID,
                      let href = epubEngine.spineHref(at: targetIndex),
                      let url = EPUBResourceURL.make(archivePath: href) else { return }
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

        private func loadPage(at url: URL, spineIndex: Int?) {
            guard let canvas, let navigation = canvas.stagingWebView.load(URLRequest(url: url)) else { return }
            pendingPage = PendingPage(navigation: navigation, spineIndex: spineIndex, requestID: session.navigationRequestID)
            canvas.beginStaging()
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
            guard let webView = canvas?.displayedWebView, lastHandledNavigationRequestID == requestID else {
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
                        loadPage(at: url, spineIndex: nil)
                    }
                    return
                }
                decisionHandler(.allow)
                return
            }

            if clickedInDisplayedPage, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                NSWorkspace.shared.open(url)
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
            while !Task.isCancelled, pendingPage?.navigation === page.navigation {
                let requestedPresentation = presentation
                let requestID = session.navigationRequestID
                let viewport = webView.bounds.size
                if viewport.width <= 0 || viewport.height <= 0 {
                    try await Task.sleep(for: .milliseconds(16))
                    continue
                }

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
                }

                guard !Task.isCancelled, pendingPage?.navigation === page.navigation else { return }
                let frame = try await webView.takeSnapshot(configuration: nil)
                if let preparedFrameState {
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
                if webView.bounds.size != viewport { continue }
                if page.spineIndex != nil, requestID != session.navigationRequestID || requestedPresentation != presentation {
                    continue
                }

                pendingPage = nil
                preparation = nil
                failedRequestID = nil
                displayedSpineIndex = page.spineIndex
                lastHandledNavigationRequestID = requestID
                lastPresentation = installedPresentation
                canvas.display(webView, frame: frame)
                if page.spineIndex != nil {
                    webView.callAsyncJavaScript(
                        "window.fastreadReader.didBecomeVisible();",
                        arguments: [:], in: nil, in: .defaultClient, completionHandler: nil
                    )
                }
                // Leave the rendered pixels in front while the live layer takes over.
                _ = try? await webView.callAsyncJavaScript(
                    "await \(EPUBReaderScript.paintPromise);", arguments: [:], in: nil, contentWorld: .defaultClient
                )
                canvas.removeCover(for: frame)
                return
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
            default:
                break
            }
        }
    }
}
