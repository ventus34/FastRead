@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

struct ReaderWindowContainer: View {
    let url: URL
    var browseFolder = true
    @State private var content: Content = .opening

    private enum Content {
        case opening
        case books([FolderBook], hasImages: Bool)
        case reader(ReaderSession)
        case failed(String)
    }

    var body: some View {
        Group {
            switch content {
            case .reader(let session):
                ReaderWindowView(session: session)
                    .frame(minWidth: 420, minHeight: 300)
            case .books(let books, let hasImages):
                FolderBooksView(folder: url, books: books, hasImages: hasImages)
            case .failed(let loadError):
                ContentUnavailableView {
                    Label("Unable to Open Document", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError).frame(maxWidth: 440)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .opening:
                ProgressView("Opening \(url.lastPathComponent)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            content = .opening
            do {
                if browseFolder {
                    let folder = try await DocumentLoader.folderContents(at: url)
                    try Task.checkCancellation()
                    if !folder.books.isEmpty {
                        content = .books(folder.books, hasImages: folder.hasImages)
                        return
                    }
                }
                let session = try await ReaderSession.open(url: url)
                try Task.checkCancellation()
                NSDocumentController.shared.noteNewRecentDocumentURL(session.sourceURL)
                content = .reader(session)
            } catch is CancellationError {
                return
            } catch {
                content = .failed(error.localizedDescription)
            }
        }
    }
}

@MainActor
private final class ReaderWindowBox {
    weak var window: NSWindow?
    weak var illustrationBrowser: IllustrationBrowserState?
    var isPresentingOverlay: Bool = false
}

private struct HostingWindowFinder: NSViewRepresentable {
    let windowBox: ReaderWindowBox

    func makeNSView(context: Context) -> WindowTrackingNSView {
        let view = WindowTrackingNSView()
        view.onWindowChange = { [weak windowBox] win in
            windowBox?.window = win
        }
        return view
    }

    func updateNSView(_ nsView: WindowTrackingNSView, context: Context) {
        if windowBox.window !== nsView.window {
            windowBox.window = nsView.window
        }
    }

    final class WindowTrackingNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

struct ReaderWindowView: View {
    @Bindable var session: ReaderSession
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    @State private var showSidebar = false
    @State private var showChrome = true
    @State private var showSearchBar = false
    @State private var showTypographyPopover = false
    @State private var showJumpPopover = false
    @State private var jumpPageInput = ""
    @State private var isBrowsingIllustrations = false
    @State private var illustrationBrowser = IllustrationBrowserState()
    @State private var exportSheetConfig: ExportSheetLaunchConfig?
    @State private var keyMonitor: Any?
    @State private var searchTask: Task<Void, Never>?
    @State private var windowBox = ReaderWindowBox()

    var body: some View {
        VStack(spacing: 0) {
            if showSearchBar && session.capabilities.supportsSearch {
                searchBarView
                Divider()
            }

            HStack(spacing: 0) {
                if showSidebar {
                    SidebarView(
                        session: session,
                        onOpenExportSelected: { selectedIndices in
                            if selectedIndices.count == 2 {
                                let sorted = selectedIndices.sorted()
                                exportSheetConfig = ExportSheetLaunchConfig(
                                    initialMode: .spread,
                                    leftPageIndex: session.direction == .leftToRight ? sorted[0] : sorted[1],
                                    rightPageIndex: session.direction == .leftToRight ? sorted[1] : sorted[0],
                                    batchIndices: sorted
                                )
                            } else {
                                exportSheetConfig = ExportSheetLaunchConfig(
                                    initialMode: .original,
                                    leftPageIndex: selectedIndices.sorted().first ?? session.currentPageIndex,
                                    rightPageIndex: min(session.totalPages - 1, (selectedIndices.sorted().first ?? 0) + 1),
                                    batchIndices: selectedIndices.sorted()
                                )
                            }
                        },
                        onOpenIllustrations: toggleIllustrations
                    )
                    .frame(width: 248)
                    Divider()
                }

                readerCanvasHost
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if showChrome {
                Divider()
                bottomNavigationBar
            }
        }
        .allowsHitTesting(!isBrowsingIllustrations)
        .accessibilityHidden(isBrowsingIllustrations)
        .overlay {
            if isBrowsingIllustrations, case .epub(let epub) = session.engine {
                IllustrationsGalleryView(session: session, epub: epub, browser: illustrationBrowser) {
                    setBrowsingIllustrations(false)
                }
            }
        }
        .background(HostingWindowFinder(windowBox: windowBox).frame(width: 0, height: 0))
        .navigationTitle("FastRead — \(session.metadata.title)")
        .toolbar {
            if showChrome {
                readerToolbar
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let droppedURL = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        openWindow(id: "reader", value: droppedURL)
                    }
                }
                return true
            }
            return false
        }
        .focusedSceneValue(\.activeReaderActions, makeActions())
        .sheet(item: $exportSheetConfig) { config in
            ExportSheetView(session: session, config: config)
        }
        .alert("Notice", isPresented: Binding(
            get: { session.errorBannerMessage != nil },
            set: { if !$0 { session.errorBannerMessage = nil } }
        )) {
            Button("OK", role: .cancel) { session.errorBannerMessage = nil }
        } message: {
            Text(session.errorBannerMessage ?? "")
        }
        .onChange(of: showJumpPopover) { _, _ in syncOverlayFlag() }
        .onChange(of: showTypographyPopover) { _, _ in syncOverlayFlag() }
        .onChange(of: exportSheetConfig?.id) { _, _ in syncOverlayFlag() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            Task { await session.persistNow() }
        }
        .onAppear {
            syncOverlayFlag()
            installKeyMonitor()
        }
        .onDisappear {
            searchTask?.cancel()
            removeKeyMonitor()
            Task { await session.persistNow() }
        }
    }

    @ViewBuilder
    private var readerCanvasHost: some View {
        switch session.engine {
        case .image:
            ImageReaderCanvasView(
                session: session,
                onExportPage: { pageIdx, op in
                    openExportForPage(pageIdx, operation: op)
                },
                onExportCurrentSpread: {
                    openCurrentSpreadExport()
                }
            )
        case .pdf:
            PDFReaderCanvasView(
                session: session,
                onExportPage: { pageIdx in
                    openExportForPage(pageIdx, operation: .renderedPage)
                },
                onExportCurrentSpread: {
                    openCurrentSpreadExport()
                }
            )
        case .epub(let epubEngine):
            if session.metadata.format == .epubFixed && epubEngine.allFixedPagesArePureImages {
                ImageReaderCanvasView(
                    session: session,
                    onExportPage: { pageIdx, op in
                        openExportForPage(pageIdx, operation: op)
                    },
                    onExportCurrentSpread: {
                        openCurrentSpreadExport()
                    }
                )
            } else {
                let palette = EPUBReaderPalette(theme: session.typography.theme, systemIsDark: colorScheme == .dark)
                EPUBWebReaderView(session: session, epubEngine: epubEngine, palette: palette)
                    .background(Color(nsColor: palette.backgroundColor))
            }
        }
    }

    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button(action: openFileOrFolderPanel) {
                Label("Open", systemImage: "folder")
            }
            .help("Open Document or Folder (⌘O)")

            if !isBrowsingIllustrations {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showSidebar.toggle()
                    }
                } label: {
                    Label("Sidebar", systemImage: "sidebar.left")
                }
                .help("Toggle Sidebar (⌘⇧T)")
            }
        }

        ToolbarItemGroup(placement: .principal) {
            if isBrowsingIllustrations {
                Text("Illustrations")
                    .font(.callout.weight(.medium))
            } else {
                bookToolbarControls
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if !isBrowsingIllustrations {
                Button {
                    session.toggleBookmark()
                } label: {
                    Label("Bookmark", systemImage: session.isCurrentLocationBookmarked ? "bookmark.fill" : "bookmark")
                }
                .help("Toggle Bookmark (⌘B)")

                Button {
                    openDefaultExport()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export Page or Spread (⌘E)")
            }
        }
    }

    @ViewBuilder
    private var bookToolbarControls: some View {
        if session.capabilities.supportsDoublePage || session.capabilities.supportsContinuous {
            Picker("Layout", selection: $session.layout) {
                Text("Single").tag(ReadingLayout.singlePage)
                if session.capabilities.supportsDoublePage {
                    Text("Double").tag(ReadingLayout.doublePage)
                }
                if session.capabilities.supportsContinuous {
                    Text("Scroll").tag(ReadingLayout.continuous)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: session.capabilities.supportsDoublePage ? 190 : 130)
            .help(session.layout == .continuous ? "Scroll with ↑ and ↓" : "Reading Layout")
        }

        if session.capabilities.supportsTypography {
            Button {
                showTypographyPopover.toggle()
            } label: {
                Text("Aa")
                    .font(.system(size: 13, weight: .semibold))
            }
            .accessibilityLabel("Typography & Theme")
            .help("Typography & Theme")
            .popover(isPresented: $showTypographyPopover, arrowEdge: .bottom) {
                TypographyPopoverView(session: session)
            }
        }

        if session.capabilities.supportsZoom {
            Menu {
                Button("Fit Page") { session.zoomMode = .fitPage }
                Button("Fit Width") { session.zoomMode = .fitWidth }
                Button("Fit Height") { session.zoomMode = .fitHeight }
                Button("Original Size (100%)") { session.zoomMode = .originalSize }
                Divider()
                Button("Zoom In (⌘+)") { session.zoomIn() }
                Button("Zoom Out (⌘-)") { session.zoomOut() }
                if session.capabilities.supportsMarginCrop {
                    Divider()
                    Toggle("Crop White Margins (Preview)", isOn: $session.cropWhiteMargins)
                }
            } label: {
                Label(session.zoomMode.displayName, systemImage: "magnifyingglass")
            }
        }

        if session.capabilities.supportsReadingDirection {
            Button {
                session.toggleReadingDirection()
            } label: {
                Label(session.direction.displayName, systemImage: session.direction == .rightToLeft ? "arrow.left.to.line" : "arrow.right.to.line")
            }
            .help("Reading Direction: \(session.direction.displayName) (R)")
        }

        if session.capabilities.supportsSpreadShift && session.layout == .doublePage {
            Button {
                session.togglePairingShift()
            } label: {
                Label("Shift", systemImage: "rectangle.split.2x1")
            }
            .help("Shift Page Pairing (S)")
        }
        if session.metadata.format.isEPUB {
            Button(action: toggleIllustrations) {
                HStack(spacing: 5) {
                    Image(systemName: "photo.on.rectangle.angled")
                    Text("Illustrations")
                }
                .fixedSize()
            }
            .accessibilityLabel("Illustrations")
            .help("Browse Illustrations (⌘⇧I)")
        }
    }

    private var bottomNavigationBar: some View {
        let isReflowable = session.metadata.format == .epubReflowable
        let jumpLabel = isReflowable ? "Section" : "Page"
        return HStack(spacing: 12) {
            Button {
                session.previousPage()
            } label: {
                Image(systemName: "chevron.left")
            }
            .accessibilityLabel("Previous Page")
            .buttonStyle(.borderless)
            .disabled(isReflowable
                      ? (session.currentEPUBSpineIndex == 0 && session.currentEPUBProgression <= 0.001)
                      : session.currentSpreadIndex == 0)

            Slider(
                value: Binding(
                    get: { session.progressFraction },
                    set: { session.jumpToProgress($0) }
                ),
                in: 0...1
            )

            Button {
                session.nextPage()
            } label: {
                Image(systemName: "chevron.right")
            }
            .accessibilityLabel("Next Page")
            .buttonStyle(.borderless)
            .disabled(isReflowable
                      ? (session.currentEPUBSpineIndex + 1 >= session.totalPages && session.currentEPUBAtEnd)
                      : session.currentSpreadIndex + 1 >= session.spreads.count)

            Button {
                jumpPageInput = "\(session.activePageIndex + 1)"
                showJumpPopover = true
            } label: {
                Text(session.positionStatusLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 96, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showJumpPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Go to \(jumpLabel) (1–\(max(1, session.totalPages)))")
                        .font(.caption.weight(.semibold))
                    HStack {
                        TextField(jumpLabel, text: $jumpPageInput)
                            .frame(width: 80)
                            .onSubmit { submitJumpToPage() }
                        Button("Go") { submitJumpToPage() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(12)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var searchBarView: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find in book…", text: $session.searchQuery)
                .textFieldStyle(.plain)
                .onSubmit {
                    triggerSearch()
                }

            if session.isSearching {
                ProgressView()
                    .controlSize(.small)
            } else if !session.searchResults.isEmpty {
                Text("\(session.activeSearchResultIndex + 1) of \(session.searchResults.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button { session.previousSearchResult() } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                Button { session.nextSearchResult() } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
            }

            Button("Search") {
                triggerSearch()
            }
            .controlSize(.small)

            Button {
                showSearchBar = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
    }

    // MARK: - Actions & Shortcuts

    private func syncOverlayFlag() {
        windowBox.isPresentingOverlay = showJumpPopover
            || showTypographyPopover
            || (exportSheetConfig != nil)
        windowBox.illustrationBrowser = isBrowsingIllustrations ? illustrationBrowser : nil
    }

    private func toggleIllustrations() {
        setBrowsingIllustrations(!isBrowsingIllustrations)
    }

    private func setBrowsingIllustrations(_ showing: Bool) {
        guard session.metadata.format.isEPUB else { return }
        showJumpPopover = false
        showTypographyPopover = false
        isBrowsingIllustrations = showing
        if showing { windowBox.window?.makeFirstResponder(nil) }
        syncOverlayFlag()
    }

    private func triggerSearch() {
        searchTask?.cancel()
        let query = session.searchQuery
        searchTask = Task {
            await session.performSearch(query)
        }
    }

    private func submitJumpToPage() {
        if let num = Int(jumpPageInput.trimmingCharacters(in: .whitespacesAndNewlines)), num >= 1 {
            session.jumpToPage(num - 1)
        }
        showJumpPopover = false
    }

    private func openDefaultExport() {
        if session.layout == .doublePage, let spread = session.currentSpread, case .pair(let a, let b) = spread {
            let visual = spread.visualIndices(direction: session.direction)
            exportSheetConfig = ExportSheetLaunchConfig(
                initialMode: .spread,
                leftPageIndex: visual[0],
                rightPageIndex: visual[1],
                batchIndices: [a, b]
            )
        } else {
            let targetPage = session.activePageIndex
            let op: ExportOperation = session.canExportOriginal(forPage: targetPage) ? .original : .renderedPage
            openExportForPage(targetPage, operation: op)
        }
    }

    private func openExportForPage(_ pageIdx: Int, operation: ExportOperation) {
        let clamped = max(0, min(max(0, session.totalPages - 1), pageIdx))
        let next = min(max(0, session.totalPages - 1), clamped + 1)
        exportSheetConfig = ExportSheetLaunchConfig(
            initialMode: operation,
            leftPageIndex: clamped,
            rightPageIndex: next,
            batchIndices: [clamped]
        )
    }

    private func openCurrentSpreadExport() {
        if let spread = session.currentSpread, case .pair = spread {
            let visual = spread.visualIndices(direction: session.direction)
            exportSheetConfig = ExportSheetLaunchConfig(
                initialMode: .spread,
                leftPageIndex: visual[0],
                rightPageIndex: visual[1],
                batchIndices: visual
            )
        } else {
            let p1 = session.activePageIndex
            let p2 = min(max(0, session.totalPages - 1), p1 + 1)
            exportSheetConfig = ExportSheetLaunchConfig(
                initialMode: .spread,
                leftPageIndex: session.direction == .leftToRight ? p1 : p2,
                rightPageIndex: session.direction == .leftToRight ? p2 : p1,
                batchIndices: [p1, p2]
            )
        }
    }

    private func makeActions() -> ReaderWindowActions {
        ReaderWindowActions(
            toggleSidebar: { withAnimation(.easeInOut(duration: 0.16)) { showSidebar.toggle() } },
            toggleChrome: { withAnimation(.easeInOut(duration: 0.16)) { showChrome.toggle() } },
            toggleSearch: { showSearchBar.toggle() },
            toggleJumpToPage: {
                jumpPageInput = "\(session.activePageIndex + 1)"
                showJumpPopover.toggle()
            },
            openExportPage: { openDefaultExport() },
            openExportSpread: { openCurrentSpreadExport() },
            toggleIllustrations: toggleIllustrations,
            nextPage: { if isBrowsingIllustrations { illustrationBrowser.step(1) } else { session.nextPage() } },
            previousPage: { if isBrowsingIllustrations { illustrationBrowser.step(-1) } else { session.previousPage() } },
            toggleDoublePage: { session.toggleDoublePage() },
            toggleDirection: { session.toggleReadingDirection() },
            togglePairingShift: { session.togglePairingShift() },
            toggleCoverStandalone: { session.coverIsStandalone.toggle() },
            toggleCropMargins: { session.cropWhiteMargins.toggle() },
            toggleBookmark: { session.toggleBookmark() },
            zoomIn: { session.zoomIn() },
            zoomOut: { session.zoomOut() },
            resetZoom: { session.resetZoom() },
            capabilities: session.capabilities,
            canBrowseIllustrations: session.metadata.format.isEPUB,
            isBrowsingIllustrations: isBrowsingIllustrations
        )
    }

    @MainActor
    private func openFileOrFolderPanel() {
        for url in ReaderSourcePicker.choose() {
            openWindow(id: "reader", value: url)
        }
    }

    private func installKeyMonitor() {
        let box = windowBox
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak session, weak box] event in
            guard let session, let box, let hostWindow = box.window else { return event }
            // Strictly match this specific NSWindow instance and ignore events when sheets, popovers, or text inputs are active
            guard event.window === hostWindow,
                  NSApp.keyWindow === hostWindow,
                  hostWindow.attachedSheet == nil,
                  !box.isPresentingOverlay else {
                return event
            }
            if let responder = hostWindow.firstResponder,
               responder is NSText || responder is NSTextField || responder is NSTableView ||
               responder is NSSegmentedControl || responder is NSSlider {
                return event
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option) {
                return event
            }

            if let browser = box.illustrationBrowser {
                guard !browser.showsGrid else { return event }
                switch event.keyCode {
                case 123: browser.step(-1)
                case 124: browser.step(1)
                case 49: browser.step(modifiers.contains(.shift) ? -1 : 1)
                default: return event
                }
                return nil
            }

            if session.layout == .continuous {
                let backwardIsLeft = session.metadata.format == .epubReflowable || session.direction == .leftToRight
                let step: (delta: Int, byPage: Bool)? = switch event.keyCode {
                case 123: (backwardIsLeft ? -1 : 1, true)
                case 124: (backwardIsLeft ? 1 : -1, true)
                case 125: (1, false)
                case 126: (-1, false)
                case 49: (modifiers.contains(.shift) ? -1 : 1, true)
                default: nil
                }
                if let step, session.continuousKeyboardScrollHandler?(step.delta, step.byPage) == true {
                    return nil
                }
            }

            switch event.keyCode {
            case 123: // Left Arrow
                if session.metadata.format == .epubReflowable {
                    session.previousPage()
                } else {
                    session.navigateSpatial(left: true)
                }
                return nil
            case 124: // Right Arrow
                if session.metadata.format == .epubReflowable {
                    session.nextPage()
                } else {
                    session.navigateSpatial(left: false)
                }
                return nil
            case 49: // Space
                if modifiers.contains(.shift) {
                    session.previousPage()
                } else {
                    session.nextPage()
                }
                return nil
            default:
                break
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case "d":
                session.toggleDoublePage()
                return nil
            case "r":
                session.toggleReadingDirection()
                return nil
            case "s":
                session.togglePairingShift()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}
