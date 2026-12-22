@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

struct ReaderWindowContainer: View {
    let url: URL
    var browseFolder = true
    @State private var content: Content = .opening
    @State private var passwordError: String?

    private enum Content {
        case opening
        case books([FolderBook], hasImages: Bool)
        case passwordRequired(String)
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
            case .passwordRequired(let filename):
                PDFPasswordPromptView(filename: filename, errorMessage: passwordError) { password in
                    Task {
                        await openDocument(password: password)
                    }
                }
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
            await openDocument(password: nil)
        }
    }

    @MainActor
    private func openDocument(password: String?) async {
        content = .opening
        do {
            if browseFolder && password == nil {
                let folder = try await DocumentLoader.folderContents(at: url)
                try Task.checkCancellation()
                if !folder.books.isEmpty {
                    content = .books(folder.books, hasImages: folder.hasImages)
                    return
                }
            }
            let session = try await ReaderSession.open(url: url, password: password)
            try Task.checkCancellation()
            NSDocumentController.shared.noteNewRecentDocumentURL(session.sourceURL)
            passwordError = nil
            content = .reader(session)
        } catch is CancellationError {
            return
        } catch DocumentError.passwordRequired(let filename) {
            passwordError = password == nil ? nil : "Incorrect password. Please try again."
            content = .passwordRequired(filename)
        } catch {
            content = .failed(error.localizedDescription)
        }
    }
}

@MainActor
private final class ReaderWindowBox {
    weak var window: NSWindow?
    weak var illustrationBrowser: IllustrationBrowserState?
    var isPresentingOverlay: Bool = false
    var toggleLoupe: ((Bool) -> Void)?
    var handleEscape: (() -> Bool)?
    var handleExtraKey: ((NSEvent) -> Bool)?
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

private struct AddNoteDraft: Identifiable {
    let id = UUID()
    let quote: String
    let textOffset: Int?
    let textLength: Int?
}

struct ReaderWindowView: View {
    @Bindable var session: ReaderSession
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    @State private var showSidebar = false
    @State private var showChrome = true
    @State private var showSearchBar = false
    @State private var showTypographyPopover = false
    @State private var showFilterPopover = false
    @State private var showJumpPopover = false
    @State private var showInspectorSheet = false
    @State private var showShortcutsSheet = false
    @State private var noteDraft: AddNoteDraft?
    @State private var jumpPageInput = ""
    @State private var isBrowsingIllustrations = false
    @State private var isLoupeActive = false
    @State private var illustrationBrowser = IllustrationBrowserState()
    @State private var exportSheetConfig: ExportSheetLaunchConfig?
    @State private var keyMonitor: Any?
    @State private var keyUpMonitor: Any?
    @State private var searchTask: Task<Void, Never>?
    @State private var siblingBooks: [FolderBook] = []
    @State private var hudMessage: String?
    @State private var hudTask: Task<Void, Never>?
    @State private var windowBox = ReaderWindowBox()
    @FocusState private var isSearchFieldFocused: Bool
    @FocusState private var isJumpFieldFocused: Bool

    private var currentSiblingIndex: Int? {
        let canonical = session.identity.canonicalPath
        return siblingBooks.firstIndex { $0.url.standardizedFileURL.resolvingSymlinksInPath().path == canonical }
    }

    private var previousSiblingBook: FolderBook? {
        guard let idx = currentSiblingIndex, idx > 0 else { return nil }
        return siblingBooks[idx - 1]
    }

    private var nextSiblingBook: FolderBook? {
        guard let idx = currentSiblingIndex, idx + 1 < siblingBooks.count else { return nil }
        return siblingBooks[idx + 1]
    }

    private var navigationSubtitleText: String {
        if let author = session.metadata.author, !author.isEmpty {
            return "\(author) · \(session.metadata.format.displayName)"
        }
        return session.metadata.format.displayName
    }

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
                        onOpenExportSelected: { selectedIndices, target in
                            openSidebarBatchExport(selectedIndices: selectedIndices, target: target)
                        },
                        onOpenIllustrations: toggleIllustrations,
                        onAddNoteForCurrentLocation: { triggerAddHighlight(withNote: true) },
                        onRestoreReaderFocus: { restoreReaderFocus() }
                    )
                    .frame(width: 256)
                    Divider()
                }

                ZStack(alignment: .bottomTrailing) {
                    readerCanvasHost
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let footnote = session.presentedFootnote {
                        FootnotePopoverView(
                            footnote: footnote,
                            onGoToSource: {
                                if session.followEPUBLink(to: footnote.targetHref, anchor: footnote.targetAnchor) {
                                    session.presentedFootnote = nil
                                } else {
                                    session.errorBannerMessage = "Unable to open the footnote reference."
                                }
                            },
                            onDismiss: {
                                session.presentedFootnote = nil
                            }
                        )
                        .padding(18)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }

                    if session.isDisplayingSupplementalEPUBPage {
                        Button {
                            session.returnFromSupplementalEPUBPage()
                        } label: {
                            Label("Back to Reading", systemImage: "chevron.left")
                                .padding(10)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(18)
                    } else if let nextBook = nextSiblingBook, session.isAtEndOfDocument && session.presentedFootnote == nil {
                        Button {
                            openSiblingBook(nextBook)
                        } label: {
                            Label("Next: \(nextBook.title)", systemImage: "arrow.right.circle.fill")
                                .font(.callout.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.regularMaterial, in: Capsule())
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(18)
                    }

                    if let hudMessage {
                        Text(hudMessage)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThickMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(.top, 16)
                            .allowsHitTesting(false)
                    }
                }
            }

            if showChrome {
                Divider()
                bottomNavigationBar
            }
        }
        .allowsHitTesting(!isBrowsingIllustrations)
        .accessibilityHidden(isBrowsingIllustrations)
        .overlay {
            if isBrowsingIllustrations, let source = session.illustrationSource {
                IllustrationsGalleryView(session: session, source: source, browser: illustrationBrowser) {
                    setBrowsingIllustrations(false)
                }
            }
        }
        .background(HostingWindowFinder(windowBox: windowBox).frame(width: 0, height: 0))
        .navigationTitle(session.metadata.title)
        .navigationSubtitle(navigationSubtitleText)
        .toolbar {
            if showChrome {
                readerToolbar
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            var handled = false
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let droppedURL = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        openWindow(id: "reader", value: droppedURL)
                    }
                }
            }
            return handled
        }
        .focusedSceneValue(\.activeReaderActions, makeActions())
        .sheet(item: $exportSheetConfig) { config in
            ExportSheetView(session: session, config: config)
        }
        .sheet(isPresented: $showInspectorSheet) {
            DocumentInspectorView(session: session)
        }
        .sheet(isPresented: $showShortcutsSheet) {
            ShortcutsSheetView()
        }
        .sheet(item: $noteDraft) { draft in
            AddNoteSheetView(
                initialQuote: draft.quote,
                onSave: { quote, note, color in
                    _ = session.addAnnotation(
                        quote: quote,
                        note: note,
                        color: color,
                        textOffset: draft.textOffset,
                        textLength: draft.textLength
                    )
                    showHUD("Saved Note")
                }
            )
        }
        .alert("Notice", isPresented: Binding(
            get: { session.errorBannerMessage != nil },
            set: { if !$0 { session.errorBannerMessage = nil } }
        )) {
            Button("OK", role: .cancel) { session.errorBannerMessage = nil }
        } message: {
            Text(session.errorBannerMessage ?? "")
        }
        .onChange(of: showJumpPopover) { _, isOpen in
            syncOverlayFlag()
            if isOpen {
                Task { @MainActor in isJumpFieldFocused = true }
            }
        }
        .onChange(of: showTypographyPopover) { _, _ in syncOverlayFlag() }
        .onChange(of: showFilterPopover) { _, _ in syncOverlayFlag() }
        .onChange(of: showInspectorSheet) { _, _ in syncOverlayFlag() }
        .onChange(of: showShortcutsSheet) { _, _ in syncOverlayFlag() }
        .onChange(of: noteDraft?.id) { _, _ in syncOverlayFlag() }
        .onChange(of: exportSheetConfig?.id) { _, _ in syncOverlayFlag() }
        .task(id: session.sourceURL) {
            siblingBooks = await DocumentLoader.siblingBooks(for: session.sourceURL)
        }
        .onAppear {
            ActiveSessionRegistry.shared.register(session)
            windowBox.toggleLoupe = { active in
                isLoupeActive = active
            }
            windowBox.handleEscape = { handleEscapeKey() }
            windowBox.handleExtraKey = { event in handleExtraShortcuts(event) }
            syncOverlayFlag()
            installKeyMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let win = note.object as? NSWindow, win === windowBox.window {
                isLoupeActive = false
            }
        }
        .onDisappear {
            ActiveSessionRegistry.shared.unregister(session)
            windowBox.handleEscape = nil
            windowBox.handleExtraKey = nil
            windowBox.toggleLoupe = nil
            isLoupeActive = false
            searchTask?.cancel()
            session.cancelSearch()
            hudTask?.cancel()
            removeKeyMonitor()
            session.flushPreferencesNow()
            Task { await session.persistNow() }
        }
    }

    @ViewBuilder
    private var readerCanvasHost: some View {
        switch session.engine {
        case .image:
            ImageReaderCanvasView(
                session: session,
                isLoupeActive: isLoupeActive,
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
                isLoupeActive: isLoupeActive,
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
                    isLoupeActive: isLoupeActive,
                    onExportPage: { pageIdx, op in
                        openExportForPage(pageIdx, operation: op)
                    },
                    onExportCurrentSpread: {
                        openCurrentSpreadExport()
                    }
                )
            } else {
                let palette = EPUBReaderPalette(theme: session.typography.theme, systemIsDark: colorScheme == .dark)
                EPUBWebReaderView(
                    session: session,
                    epubEngine: epubEngine,
                    palette: palette,
                    onRequestHighlight: { withNote in
                        triggerAddHighlight(withNote: withNote)
                    }
                )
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
                    restoreReaderFocus()
                } label: {
                    Label("Sidebar", systemImage: "sidebar.left")
                }
                .help("Toggle Sidebar (⌘⇧T)")

                if session.canGoBack || session.canGoForward {
                    Button {
                        session.goBack()
                    } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .disabled(!session.canGoBack)
                    .help("Back in History (⌘[)")

                    Button {
                        session.goForward()
                    } label: {
                        Label("Forward", systemImage: "chevron.forward")
                    }
                    .disabled(!session.canGoForward)
                    .help("Forward in History (⌘])")
                }
            }
        }

        if isBrowsingIllustrations {
            ToolbarItem(placement: .principal) {
                Text("Illustrations")
                    .font(.callout.weight(.medium))
            }
        } else {
            bookToolbarControls
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.toggleBookmark()
                    restoreReaderFocus()
                } label: {
                    Label("Bookmark", systemImage: session.isCurrentLocationBookmarked ? "bookmark.fill" : "bookmark")
                }
                .help("Toggle Bookmark (⌘B)")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    showInspectorSheet = true
                } label: {
                    Label("Info", systemImage: "info.circle")
                }
                .help("Document Info (⌘I)")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    openDefaultExport()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export Page or Spread (⌘E)")
            }
        }
    }

    @ToolbarContentBuilder
    private var bookToolbarControls: some ToolbarContent {
        if session.capabilities.supportsDoublePage || session.capabilities.supportsContinuous || session.capabilities.supportsWebtoon {
            ToolbarItem(placement: .primaryAction) {
                layoutMenu
            }
        }

        if session.capabilities.supportsTypography {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showTypographyPopover.toggle()
                } label: {
                    Label("Typography & Theme", systemImage: "textformat")
                }
                .help("Typography & Theme")
                .popover(isPresented: $showTypographyPopover, arrowEdge: .bottom) {
                    TypographyPopoverView(session: session)
                }
            }
        }

        if session.capabilities.supportsImageFilters {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showFilterPopover.toggle()
                } label: {
                    Label("Filters", systemImage: session.imageFilter.isIdentity ? "camera.filters" : "wand.and.stars")
                }
                .help("Image & Page Filters")
                .popover(isPresented: $showFilterPopover, arrowEdge: .bottom) {
                    ImageFilterPopoverView(session: session)
                }
            }
        }

        if session.capabilities.supportsZoom {
            ToolbarItem(placement: .primaryAction) {
                zoomMenu
            }
        }

        if session.capabilities.supportsReadingDirection {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.toggleReadingDirection()
                    restoreReaderFocus()
                } label: {
                    Label(session.direction.displayName, systemImage: session.direction == .rightToLeft ? "arrow.left.to.line" : "arrow.right.to.line")
                }
                .help("Reading Direction: \(session.direction.displayName) (R)")
            }
        }

        if session.capabilities.supportsSpreadShift && session.layout == .doublePage {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.togglePairingShift()
                    restoreReaderFocus()
                } label: {
                    Label("Shift", systemImage: "rectangle.split.2x1")
                }
                .help("Shift Page Pairing (S)")
            }
        }

        if session.illustrationSource != nil {
            ToolbarItem(placement: .primaryAction) {
                Button(action: toggleIllustrations) {
                    Label("Illustrations", systemImage: "photo.on.rectangle.angled")
                }
                .help("Browse Illustrations (⌘⇧I)")
            }
        }
    }

    private var layoutMenu: some View {
        Menu {
            Picker("Reading Layout", selection: Binding(
                get: { session.layout },
                set: { layout in
                    session.layout = layout
                    restoreReaderFocus()
                }
            )) {
                Text("Single Page").tag(ReadingLayout.singlePage)
                if session.capabilities.supportsDoublePage {
                    Text("Double Page").tag(ReadingLayout.doublePage)
                }
                if session.capabilities.supportsContinuous {
                    Text("Continuous Scroll").tag(ReadingLayout.continuous)
                }
                if session.capabilities.supportsWebtoon {
                    Text("Webtoon").tag(ReadingLayout.webtoon)
                }
            }
            .pickerStyle(.inline)
            if session.supportsSplitSpreads {
                Divider()
                Toggle("Auto-Join Split Spreads", isOn: $session.autoJoinSpreads)
                    .disabled(session.layout.isContinuousScroll)
                Toggle("Standalone Cover Page", isOn: $session.coverIsStandalone)
                    .disabled(session.layout.isContinuousScroll)
            }
        } label: {
            Label("Reading Layout", systemImage: layoutSymbol)
        }
        .help("Reading Layout: \(session.layout.displayName) (1 / 2 / 3 / 4)")
        .accessibilityValue(session.layout.displayName)
    }

    private var layoutSymbol: String {
        switch session.layout {
        case .singlePage: "doc"
        case .doublePage: "book"
        case .continuous: "arrow.up.and.down"
        case .webtoon: "rectangle.portrait.split.2x1"
        }
    }

    private var zoomMenu: some View {
        Menu {
            Button("Fit Page (0)") { session.zoomMode = .fitPage }
            Button("Fit Width (W)") { session.zoomMode = .fitWidth }
            Button("Fit Height (H)") { session.zoomMode = .fitHeight }
            Button("Original Size (100%)") { session.zoomMode = .originalSize }
            Divider()
            Button("Zoom In (⌘+)") { session.zoomIn() }
            Button("Zoom Out (⌘-)") { session.zoomOut() }
            if session.capabilities.supportsMarginCrop {
                Divider()
                Toggle("Crop White Margins (Preview)", isOn: $session.cropWhiteMargins)
                if session.cropWhiteMargins {
                    Toggle("Lock Uniform Margin Crop", isOn: $session.uniformMarginCrop)
                }
            }
        } label: {
            Label(session.zoomMode.displayName, systemImage: "magnifyingglass")
        }
    }

    private var bottomNavigationBar: some View {
        let isReflowable = session.metadata.format == .epubReflowable
        let jumpLabel = isReflowable ? "Section" : "Page"
        return HStack(spacing: 12) {
            Button {
                session.previousPage()
                restoreReaderFocus()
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
                restoreReaderFocus()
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
                            .focused($isJumpFieldFocused)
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
                .focused($isSearchFieldFocused)
                .textFieldStyle(.plain)
                .onSubmit {
                    triggerSearch()
                }
                .onExitCommand {
                    closeSearchBar()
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
                closeSearchBar()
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

    private func restoreReaderFocus() {
        windowBox.window?.makeFirstResponder(nil)
    }

    private func showHUD(_ text: String) {
        hudTask?.cancel()
        hudMessage = text
        hudTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            hudMessage = nil
        }
    }

    private func syncOverlayFlag() {
        windowBox.isPresentingOverlay = showJumpPopover
            || showTypographyPopover
            || showFilterPopover
            || showInspectorSheet
            || showShortcutsSheet
            || (noteDraft != nil)
            || (exportSheetConfig != nil)
        windowBox.illustrationBrowser = isBrowsingIllustrations ? illustrationBrowser : nil
    }

    private func toggleIllustrations() {
        setBrowsingIllustrations(!isBrowsingIllustrations)
    }

    private func setBrowsingIllustrations(_ showing: Bool) {
        guard session.illustrationSource != nil else { return }
        showJumpPopover = false
        showTypographyPopover = false
        showFilterPopover = false
        isBrowsingIllustrations = showing
        if showing { windowBox.window?.makeFirstResponder(nil) }
        syncOverlayFlag()
    }

    private func openSearchBarAndFocus() {
        if !showSearchBar {
            showSearchBar = true
        }
        Task { @MainActor in
            isSearchFieldFocused = true
        }
    }

    private func closeSearchBar() {
        searchTask?.cancel()
        searchTask = nil
        session.cancelSearch()
        showSearchBar = false
        restoreReaderFocus()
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
        restoreReaderFocus()
    }

    private func triggerAddHighlight(withNote: Bool) {
        guard !session.isDisplayingSupplementalEPUBPage else {
            showHUD("Return to the book to add an annotation.")
            return
        }
        Task { @MainActor in
            if session.metadata.format.isEPUB,
               let selected = await session.captureEPUBSelectionHandler?() {
                if !withNote {
                    _ = session.addAnnotation(
                        quote: selected.quote,
                        note: "",
                        color: .yellow,
                        textOffset: selected.textOffset,
                        textLength: selected.textLength
                    )
                    showHUD("Highlighted")
                } else {
                    noteDraft = AddNoteDraft(
                        quote: selected.quote,
                        textOffset: selected.textOffset,
                        textLength: selected.textLength
                    )
                }
            } else {
                noteDraft = AddNoteDraft(
                    quote: "",
                    textOffset: nil,
                    textLength: nil
                )
            }
        }
    }

    private func quickCopyCurrent() {
        Task {
            do {
                let image: CGImage
                if let spread = session.currentSpread,
                   case .pair = spread {
                    let visual = spread.visualIndices(direction: session.direction)
                    let options = SpreadCompositionOptions(
                        scalingMode: session.isJoinedSpread(spread) ? .matchMaxHeight : .preserveSourceResolution
                    )
                    let leftCG = try await session.renderExportImage(forPage: visual[0], pdfDPI: 300)
                    let rightCG = try await session.renderExportImage(forPage: visual[1], pdfDPI: 300)
                    image = try await ExportService.runCancellable {
                        try SpreadCompositor.composite(left: leftCG, right: rightCG, options: options)
                    }
                } else {
                    image = try await session.renderExportImage(forPage: session.activePageIndex, pdfDPI: 300)
                }
                let nsImg = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
                showHUD("Copied to Clipboard")
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func quickExportOriginal() {
        let pageIdx = session.activePageIndex
        guard session.canExportOriginal(forPage: pageIdx) else { return }

        let targetDir: URL
        if let resolvedDir = CanvasSupport.resolveExportDirectoryURL() {
            targetDir = resolvedDir
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Choose Quick Export Folder"
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            var prefs = AppPreferences.shared.data
            prefs.lastExportDirectoryPath = picked.path
            prefs.lastExportDirectoryBookmark = try? picked.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            AppPreferences.shared.data = prefs
            targetDir = picked
        }

        let title = session.metadata.title
        let sourceURL = session.sourceURL
        Task {
            do {
                guard let payload = try await session.originalExportPayload(forPage: pageIdx) else { return }
                let filename = ExportNaming.singlePageFilename(
                    bookTitle: title, oneBasedPage: pageIdx + 1, fileExtension: payload.fileExtension
                )
                let savedURL = try await ExportService.runCancellable {
                    try ExportService.exportNewFile(payload.data, named: filename, in: targetDir, sourceDocumentURL: sourceURL)
                }
                showHUD("Saved \(savedURL.lastPathComponent)")
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func openSidebarBatchExport(selectedIndices: Set<Int>, target: SidebarBatchExportTarget) {
        let sorted = selectedIndices.sorted()
        let first = sorted.first ?? session.currentPageIndex
        let second = min(max(0, session.totalPages - 1), first + 1)
        let batchTarget: ExportBatchTarget = switch target {
        case .images: .imagesFolder
        case .pdf: .pdf
        case .cbz: .cbz
        }
        let op: ExportOperation = session.canExportOriginal(forPage: first) ? .original : .renderedPage
        exportSheetConfig = ExportSheetLaunchConfig(
            initialMode: op,
            leftPageIndex: first,
            rightPageIndex: second,
            batchIndices: sorted,
            initialBatchTarget: batchTarget
        )
    }

    private func openDefaultExport() {
        if let spread = session.currentSpread, case .pair(let a, let b) = spread {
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

    private func openSiblingBook(_ book: FolderBook) {
        openWindow(id: "reader", value: book.url)
    }

    private func handleEscapeKey() -> Bool {
        if isLoupeActive {
            isLoupeActive = false
            return true
        }
        if session.presentedFootnote != nil {
            session.presentedFootnote = nil
            return true
        }
        if showSearchBar {
            closeSearchBar()
            return true
        }
        if session.returnFromSupplementalEPUBPage() { return true }
        if isBrowsingIllustrations {
            setBrowsingIllustrations(false)
            return true
        }
        if !showChrome {
            withAnimation(.easeInOut(duration: 0.16)) { showChrome = true }
            return true
        }
        return false
    }

    private func handleExtraShortcuts(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 121: // Page Down
            if session.layout.isContinuousScroll {
                _ = session.continuousKeyboardScrollHandler?(1, true)
            } else {
                session.nextPage()
            }
            return true
        case 116: // Page Up
            if session.layout.isContinuousScroll {
                _ = session.continuousKeyboardScrollHandler?(-1, true)
            } else {
                session.previousPage()
            }
            return true
        case 115: // Home
            session.jumpToPage(0)
            return true
        case 119: // End
            session.jumpToPage(max(0, session.totalPages - 1))
            return true
        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch chars {
        case "1":
            session.layout = .singlePage
            return true
        case "2":
            if session.capabilities.supportsDoublePage { session.layout = .doublePage }
            return true
        case "3":
            if session.capabilities.supportsContinuous { session.layout = .continuous }
            return true
        case "4":
            if session.capabilities.supportsWebtoon { session.layout = .webtoon }
            return true
        case "0":
            if session.capabilities.supportsZoom { session.zoomMode = .fitPage }
            return true
        case "w":
            if session.capabilities.supportsZoom { session.zoomMode = .fitWidth }
            return true
        case "h":
            if session.capabilities.supportsZoom { session.zoomMode = .fitHeight }
            return true
        case "f":
            windowBox.window?.toggleFullScreen(nil)
            return true
        case "z":
            if session.capabilities.supportsZoom && !event.isARepeat {
                isLoupeActive = true
            }
            return true
        default:
            return false
        }
    }

    private func makeActions() -> ReaderWindowActions {
        ReaderWindowActions(
            toggleSidebar: {
                withAnimation(.easeInOut(duration: 0.16)) { showSidebar.toggle() }
                restoreReaderFocus()
            },
            toggleChrome: { withAnimation(.easeInOut(duration: 0.16)) { showChrome.toggle() } },
            toggleSearch: { openSearchBarAndFocus() },
            toggleJumpToPage: {
                jumpPageInput = "\(session.activePageIndex + 1)"
                showJumpPopover.toggle()
            },
            openExportPage: { openDefaultExport() },
            openExportSpread: { openCurrentSpreadExport() },
            quickExportOriginal: { quickExportOriginal() },
            quickCopyCurrent: { quickCopyCurrent() },
            toggleIllustrations: toggleIllustrations,
            openDocumentInfo: { showInspectorSheet = true },
            openShortcuts: { showShortcutsSheet = true },
            goBack: { session.goBack() },
            goForward: { session.goForward() },
            nextPage: { if isBrowsingIllustrations { illustrationBrowser.step(1) } else { session.nextPage() } },
            previousPage: { if isBrowsingIllustrations { illustrationBrowser.step(-1) } else { session.previousPage() } },
            setLayout: { session.layout = $0 },
            toggleDoublePage: { session.toggleDoublePage() },
            toggleDirection: { session.toggleReadingDirection() },
            togglePairingShift: { session.togglePairingShift() },
            toggleCoverStandalone: { session.coverIsStandalone.toggle() },
            toggleCropMargins: { session.cropWhiteMargins.toggle() },
            toggleUniformCropMargins: { session.uniformMarginCrop.toggle() },
            toggleBookmark: { session.toggleBookmark() },
            addHighlight: { withNote in triggerAddHighlight(withNote: withNote) },
            openNextSiblingBook: { if let nextSiblingBook { openSiblingBook(nextSiblingBook) } },
            openPreviousSiblingBook: { if let previousSiblingBook { openSiblingBook(previousSiblingBook) } },
            zoomIn: { session.zoomIn() },
            zoomOut: { session.zoomOut() },
            resetZoom: { session.resetZoom() },
            setZoomMode: { session.zoomMode = $0 },
            capabilities: session.capabilities,
            canBrowseIllustrations: session.illustrationSource != nil,
            isBrowsingIllustrations: isBrowsingIllustrations,
            canGoBack: session.canGoBack,
            canGoForward: session.canGoForward,
            hasNextSiblingBook: nextSiblingBook != nil,
            hasPreviousSiblingBook: previousSiblingBook != nil,
            canQuickSaveOriginal: session.canExportOriginal(forPage: session.activePageIndex),
            isCropEnabled: session.cropWhiteMargins,
            isUniformCropEnabled: session.uniformMarginCrop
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
            guard event.window === hostWindow,
                  NSApp.keyWindow === hostWindow,
                  hostWindow.attachedSheet == nil,
                  !box.isPresentingOverlay else {
                return event
            }
            if event.keyCode == 53, box.handleEscape?() == true {
                return nil
            }
            if let responder = hostWindow.firstResponder,
               responder is NSText || responder is NSTextField || responder is NSTextView ||
               responder is NSTableView || responder is NSSegmentedControl || responder is NSSlider {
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

            if session.layout.isContinuousScroll {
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

            if box.handleExtraKey?(event) == true {
                return nil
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

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak box] event in
            if event.window === box?.window, event.charactersIgnoringModifiers?.lowercased() == "z" {
                box?.toggleLoupe?(false)
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let upMonitor = keyUpMonitor {
            NSEvent.removeMonitor(upMonitor)
            keyUpMonitor = nil
        }
    }
}

private struct AddNoteSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var quote: String
    @State private var note = ""
    @State private var color: AnnotationColor = .yellow
    let onSave: (String, String, AnnotationColor) -> Void

    init(initialQuote: String, onSave: @escaping (String, String, AnnotationColor) -> Void) {
        _quote = State(initialValue: initialQuote)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Highlight / Note")
                .font(.headline)

            Picker("Color", selection: $color) {
                ForEach(AnnotationColor.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                Text("Excerpt / Quote (optional)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Selected text or quote…", text: $quote, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Note")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.callout)
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.secondary.opacity(0.25))
                    )
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(quote, note, color)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}
