import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
public final class ReaderSession {
    public let sessionID = UUID()
    public let sourceURL: URL
    public let identity: DocumentIdentity
    public let metadata: DocumentMetadata
    public let capabilities: ReaderCapabilities
    public let engine: DocumentEngineKind
    public let toc: [TOCItem]

    public var direction: ReadingDirection {
        didSet { scheduleSave() }
    }
    public var layout: ReadingLayout {
        didSet {
            if !capabilities.supportsDoublePage && layout == .doublePage {
                layout = .singlePage
                return
            }
            if !capabilities.supportsContinuous && layout == .continuous {
                layout = .singlePage
                return
            }
            if oldValue != layout {
                replanSpreadsPreservingPosition()
                scheduleSave()
            }
        }
    }
    public var coverIsStandalone: Bool {
        didSet {
            if oldValue != coverIsStandalone {
                replanSpreadsPreservingPosition()
                scheduleSave()
            }
        }
    }
    public var pairingShift: Bool {
        didSet {
            if oldValue != pairingShift {
                replanSpreadsPreservingPosition()
                scheduleSave()
            }
        }
    }
    public var wideSpreadOverrides: [Int: Bool] {
        didSet {
            replanSpreadsPreservingPosition()
            scheduleSave()
        }
    }
    public var zoomMode: ZoomMode {
        didSet { scheduleSave() }
    }
    public var cropWhiteMargins: Bool {
        didSet { scheduleSave() }
    }
    public var usePerDocumentTypography: Bool {
        didSet {
            if oldValue != usePerDocumentTypography {
                if !usePerDocumentTypography {
                    typography = AppPreferences.shared.data.globalTypography
                }
                scheduleSave()
            }
        }
    }
    public var typography: TypographySettings {
        didSet {
            if !usePerDocumentTypography {
                AppPreferences.shared.data.globalTypography = typography
            }
            scheduleSave()
        }
    }

    public var currentSpreadIndex: Int = 0
    public var currentPageIndex: Int = 0
    public var currentEPUBSpineIndex: Int = 0
    public var currentEPUBAnchor: String?
    public var currentEPUBTextOffset: Int?
    public var currentEPUBProgression: Double = 0
    public var currentEPUBPageLabel: String = ""
    public private(set) var currentEPUBAtEnd = false
    public private(set) var currentPDFVerticalFraction: Double?
    /// Incremented exclusively on explicit programmatic navigation (page/chapter jump, TOC/bookmark/search jump,
    /// slider/button step) so scroll/WebKit views know when to scroll programmatically without fighting passive scroll.
    public var navigationRequestID: UInt64 = 0

    public var activePageIndex: Int {
        metadata.format == .epubReflowable ? currentEPUBSpineIndex : currentPageIndex
    }

    public var spreads: [PageSpread] = []
    public var bookmarks: [BookBookmark] = []
    public var searchQuery: String = ""
    public var searchResults: [SearchResult] = []
    public var activeSearchResultIndex: Int = 0
    public private(set) var presentedSearchResult: SearchResult?
    public var isSearching: Bool = false
    public var selectedSidebarPageIndices: Set<Int> = []
    public var errorBannerMessage: String?

    /// Closure registered by `EPUBWebReaderView` to capture rendered WebKit snapshots for export.
    @ObservationIgnored public var captureWebSnapshotHandler: (@MainActor () async throws -> CGImage)?
    /// Closure registered by `EPUBWebReaderView` to step pages/scroll inside the current reflowable chapter.
    @ObservationIgnored public var epubWebStepHandler: (@MainActor (_ delta: Int) -> Bool)?
    @ObservationIgnored public var continuousKeyboardScrollHandler: (@MainActor (_ delta: Int, _ byPage: Bool) -> Bool)?

    @ObservationIgnored private let autoDetectedWidePages: Set<Int>
    @ObservationIgnored private let stateStore: ReadingStateStore
    @ObservationIgnored private let prefetchCoordinator = PrefetchCoordinator()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private let securityScopedURL: URL?

    public var totalPages: Int {
        switch engine {
        case .image(let img): return img.pageCount
        case .pdf(let pdf): return pdf.pageCount
        case .epub(let epub): return epub.spineCount
        }
    }

    public var effectiveWidePages: Set<Int> {
        var result = autoDetectedWidePages
        for (idx, isWide) in wideSpreadOverrides {
            if isWide { result.insert(idx) } else { result.remove(idx) }
        }
        return result
    }

    public var currentSpread: PageSpread? {
        guard spreads.indices.contains(currentSpreadIndex) else { return nil }
        return spreads[currentSpreadIndex]
    }

    public var progressFraction: Double {
        if metadata.format == .epubReflowable {
            guard totalPages > 0 else { return 0 }
            if currentEPUBSpineIndex == totalPages - 1, currentEPUBAtEnd { return 1 }
            return (Double(currentEPUBSpineIndex) + currentEPUBProgression) / Double(totalPages)
        } else {
            guard totalPages > 1 else { return 1.0 }
            return Double(currentPageIndex) / Double(totalPages - 1)
        }
    }

    public var positionStatusLabel: String {
        if metadata.format == .epubReflowable {
            let pct = Int((progressFraction * 100).rounded())
            if !currentEPUBPageLabel.isEmpty {
                return "\(currentEPUBPageLabel) · \(pct)%"
            }
            return "Section \(currentEPUBSpineIndex + 1)/\(max(1, totalPages)) · \(pct)%"
        }
        if let spread = currentSpread {
            return spread.displayRangeLabel(totalPages: totalPages)
        }
        return "\(currentPageIndex + 1) / \(max(1, totalPages))"
    }

    public static func open(url: URL, stateStore: ReadingStateStore = .shared) async throws -> ReaderSession {
        var activeScopedURL: URL?
        if url.startAccessingSecurityScopedResource() {
            activeScopedURL = url
        } else {
            let canonicalPath = url.standardizedFileURL.resolvingSymlinksInPath().path
            if let bookmark = await stateStore.savedSecurityScopedBookmark(forCanonicalPath: canonicalPath) {
                var isStale = false
                if let restored = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ), restored.startAccessingSecurityScopedResource() {
                    activeScopedURL = restored
                }
            }
        }

        let effectiveOpenURL = activeScopedURL ?? url
        do {
            let loaded = try await DocumentLoader.open(url: effectiveOpenURL, includeBookmark: true)
            let saved = await stateStore.state(for: loaded.identity)
            let session = ReaderSession(
                sourceURL: effectiveOpenURL.standardizedFileURL.resolvingSymlinksInPath(),
                loaded: loaded,
                savedState: saved,
                stateStore: stateStore,
                securityScopedURL: activeScopedURL
            )
            await session.persistNow()
            return session
        } catch {
            activeScopedURL?.stopAccessingSecurityScopedResource()
            throw error
        }
    }

    public init(
        sourceURL: URL,
        loaded: LoadedDocument,
        savedState: DocumentReadingState?,
        stateStore: ReadingStateStore = .shared,
        securityScopedURL: URL? = nil
    ) {
        self.sourceURL = sourceURL
        self.identity = loaded.identity
        self.metadata = loaded.metadata
        self.capabilities = loaded.capabilities
        self.engine = loaded.engine
        self.toc = loaded.toc
        self.autoDetectedWidePages = loaded.widePageIndices
        self.stateStore = stateStore
        self.securityScopedURL = securityScopedURL

        let prefs = AppPreferences.shared.data
        self.direction = savedState?.direction ?? loaded.metadata.defaultDirection
        let rawInitialLayout = savedState?.layout ?? (loaded.metadata.format == .epubReflowable ? .singlePage : prefs.defaultLayout)
        if !loaded.capabilities.supportsDoublePage && rawInitialLayout == .doublePage {
            self.layout = .singlePage
        } else if !loaded.capabilities.supportsContinuous && rawInitialLayout == .continuous {
            self.layout = .singlePage
        } else {
            self.layout = rawInitialLayout
        }
        self.coverIsStandalone = savedState?.coverIsStandalone ?? prefs.defaultCoverStandalone
        self.pairingShift = savedState?.pairingShift ?? false
        self.wideSpreadOverrides = savedState?.wideSpreadOverrides ?? [:]
        self.zoomMode = savedState?.zoomMode ?? .fitPage
        self.cropWhiteMargins = savedState?.cropWhiteMargins ?? false
        self.bookmarks = savedState?.bookmarks ?? []

        if let customTypo = savedState?.customTypography {
            self.usePerDocumentTypography = true
            self.typography = customTypo
        } else {
            self.usePerDocumentTypography = false
            self.typography = prefs.globalTypography
        }

        self.spreads = SpreadPlanner.plan(
            pageCount: totalPages,
            layout: layout,
            coverIsStandalone: coverIsStandalone,
            pairingShift: pairingShift,
            widePageIndices: effectiveWidePages
        )

        if let savedState {
            applyLocator(savedState.locator)
        } else {
            self.currentPageIndex = 0
            self.currentSpreadIndex = 0
            self.currentEPUBSpineIndex = 0
        }
    }

    deinit {
        securityScopedURL?.stopAccessingSecurityScopedResource()
    }

    // MARK: - Navigation

    public func nextPage() {
        if metadata.format == .epubReflowable {
            if epubWebStepHandler?(1) == true {
                return
            }
            nextChapter()
            return
        }
        guard !spreads.isEmpty else { return }
        if currentSpreadIndex + 1 < spreads.count {
            currentSpreadIndex += 1
            syncPageIndexFromSpread()
            requestNavigation()
            triggerPrefetch()
            scheduleSave()
        }
    }

    public func previousPage() {
        if metadata.format == .epubReflowable {
            if epubWebStepHandler?(-1) == true {
                return
            }
            previousChapter(goToEnd: true)
            return
        }
        guard !spreads.isEmpty else { return }
        if currentSpreadIndex > 0 {
            currentSpreadIndex -= 1
            syncPageIndexFromSpread()
            requestNavigation()
            triggerPrefetch()
            scheduleSave()
        }
    }

    public func nextChapter() {
        guard currentEPUBSpineIndex + 1 < totalPages else { return }
        currentEPUBSpineIndex += 1
        currentPageIndex = currentEPUBSpineIndex
        currentEPUBAnchor = nil
        currentEPUBTextOffset = nil
        currentEPUBProgression = 0
        currentEPUBPageLabel = ""
        requestNavigation()
        scheduleSave()
    }

    public func previousChapter(goToEnd: Bool = false) {
        guard currentEPUBSpineIndex > 0 else { return }
        currentEPUBSpineIndex -= 1
        currentPageIndex = currentEPUBSpineIndex
        currentEPUBAnchor = nil
        currentEPUBTextOffset = nil
        currentEPUBProgression = goToEnd ? 1.0 : 0.0
        currentEPUBPageLabel = ""
        requestNavigation()
        scheduleSave()
    }

    /// Updates page/spread position from passive Continuous Scroll without bumping `navigationRequestID`.
    public func updateVisiblePageFromScroll(_ pageIndex: Int) {
        let clamped = max(0, min(max(0, totalPages - 1), pageIndex))
        guard clamped != currentPageIndex else { return }
        currentPageIndex = clamped
        currentSpreadIndex = SpreadPlanner.spreadIndex(containingPage: clamped, in: spreads)
        switch metadata.format {
        case .epubFixed:
            currentEPUBSpineIndex = clamped
            currentEPUBAnchor = nil
        case .pdf:
            currentPDFVerticalFraction = nil
            presentedSearchResult = nil
        default:
            break
        }
        triggerPrefetch()
        scheduleSave()
    }

    /// Spatial left/right arrow navigation respecting LTR vs RTL direction.
    public func navigateSpatial(left: Bool) {
        let shouldAdvance = (direction == .leftToRight) ? !left : left
        if shouldAdvance {
            nextPage()
        } else {
            previousPage()
        }
    }

    public func jumpToPage(_ pageIndex: Int) {
        let clamped = max(0, min(max(0, totalPages - 1), pageIndex))
        if metadata.format == .epubReflowable {
            currentEPUBSpineIndex = clamped
            currentPageIndex = clamped
            currentEPUBAnchor = nil
            currentEPUBTextOffset = nil
            currentEPUBProgression = 0
            currentEPUBPageLabel = ""
            requestNavigation()
            scheduleSave()
            return
        }
        currentPageIndex = clamped
        currentSpreadIndex = SpreadPlanner.spreadIndex(containingPage: clamped, in: spreads)
        if metadata.format == .epubFixed {
            currentEPUBSpineIndex = clamped
            currentEPUBAnchor = nil
        }
        requestNavigation()
        triggerPrefetch()
        scheduleSave()
    }

    public func jumpToProgress(_ fraction: Double) {
        let clamped = min(1.0, max(0.0, fraction))
        guard totalPages > 0 else { return }
        if metadata.format == .epubReflowable {
            let exact = clamped * Double(totalPages)
            let spine = min(totalPages - 1, Int(exact))
            currentEPUBSpineIndex = spine
            currentPageIndex = spine
            currentEPUBAnchor = nil
            currentEPUBTextOffset = nil
            currentEPUBProgression = exact - Double(spine)
            currentEPUBPageLabel = ""
            requestNavigation()
            scheduleSave()
            return
        }
        let targetPage = Int((clamped * Double(max(0, totalPages - 1))).rounded())
        jumpToPage(targetPage)
    }

    public func applyLocator(_ locator: ReadingLocator) {
        switch locator {
        case .image(let assetID, let fallbackIndex):
            if case .image(let img) = engine {
                let idx = img.resolvePageIndex(for: .image(assetID: assetID, fallbackIndex: fallbackIndex))
                jumpToPage(idx)
            }
        case .pdf(let pageIndex, let verticalFraction):
            jumpToPage(pageIndex)
            if let verticalFraction, verticalFraction.isFinite {
                currentPDFVerticalFraction = min(1, max(0, verticalFraction))
            }
        case .epub(let resourceHref, let anchor, let textOffset, let progression):
            // Older saved positions could contain both the last navigation anchor and a later text position.
            applyEPUBLocation(resourceHref, anchor: textOffset == nil ? anchor : nil,
                              textOffset: textOffset, progression: progression)
        }
    }

    @discardableResult
    public func followEPUBLink(to resourceHref: String, anchor: String?) -> Bool {
        applyEPUBLocation(resourceHref, anchor: anchor, textOffset: nil, progression: nil)
    }

    @discardableResult
    private func applyEPUBLocation(
        _ resourceHref: String,
        anchor: String?,
        textOffset: Int?,
        progression: Double?
    ) -> Bool {
        guard case .epub(let epub) = engine, let index = epub.spineIndex(forHref: resourceHref) else { return false }
        jumpToPage(index)
        currentEPUBAnchor = anchor
        currentEPUBTextOffset = textOffset
        currentEPUBProgression = progression ?? 0
        return true
    }

    public func updateEPUBPosition(
        spineIndex: Int,
        requestID: UInt64,
        progression: Double,
        textOffset: Int?,
        pageLabel: String,
        atEnd: Bool = false
    ) {
        guard metadata.format.isEPUB, spineIndex == activePageIndex,
              requestID == navigationRequestID, progression.isFinite else { return }
        currentEPUBAnchor = nil
        presentedSearchResult = nil
        currentEPUBProgression = min(1, max(0, progression))
        currentEPUBTextOffset = textOffset
        currentEPUBPageLabel = pageLabel
        currentEPUBAtEnd = atEnd
        scheduleSave()
    }

    public func currentLocator() -> ReadingLocator {
        switch engine {
        case .image(let img):
            return img.locator(forPage: currentPageIndex)
        case .pdf:
            return .pdf(pageIndex: currentPageIndex, verticalFraction: currentPDFVerticalFraction)
        case .epub(let epub):
            let spineIdx = metadata.format == .epubFixed ? currentPageIndex : currentEPUBSpineIndex
            let safeIdx = max(0, min(epub.spineCount - 1, spineIdx))
            let href = epub.package.spine[safeIdx].href
            return .epub(
                resourceHref: href,
                anchor: currentEPUBAnchor,
                textOffset: currentEPUBTextOffset,
                progression: currentEPUBProgression
            )
        }
    }

    // MARK: - View & Pairing Controls

    public func toggleDoublePage() {
        guard capabilities.supportsDoublePage else { return }
        layout = (layout == .doublePage) ? .singlePage : .doublePage
    }

    public func toggleReadingDirection() {
        guard capabilities.supportsReadingDirection else { return }
        direction = direction.toggled
    }

    public func togglePairingShift() {
        guard capabilities.supportsSpreadShift else { return }
        pairingShift.toggle()
    }

    public func toggleWideSpreadOverride(for pageIndex: Int) {
        let currentIsWide = effectiveWidePages.contains(pageIndex)
        wideSpreadOverrides[pageIndex] = !currentIsWide
    }

    public func zoomIn() {
        if capabilities.supportsTypography {
            typography.fontSize = min(40, typography.fontSize + 1)
            return
        }
        guard capabilities.supportsZoom else { return }
        let current = zoomMode.numericFactor ?? 1.0
        zoomMode = .custom(min(5.0, (current * 1.2 * 100).rounded() / 100))
    }

    public func zoomOut() {
        if capabilities.supportsTypography {
            typography.fontSize = max(10, typography.fontSize - 1)
            return
        }
        guard capabilities.supportsZoom else { return }
        let current = zoomMode.numericFactor ?? 1.0
        zoomMode = .custom(max(0.2, (current / 1.2 * 100).rounded() / 100))
    }

    public func resetZoom() {
        if capabilities.supportsTypography {
            typography.fontSize = AppPreferences.shared.data.globalTypography.fontSize
            return
        }
        guard capabilities.supportsZoom else { return }
        zoomMode = .fitPage
    }

    // MARK: - Bookmarks & Search

    public var isCurrentLocationBookmarked: Bool {
        let loc = currentLocator()
        return bookmarks.contains { $0.locator == loc }
    }

    public func toggleBookmark() {
        let loc = currentLocator()
        if let existingIdx = bookmarks.firstIndex(where: { $0.locator == loc }) {
            bookmarks.remove(at: existingIdx)
        } else {
            let label: String
            if metadata.format == .epubReflowable {
                label = "Section \(currentEPUBSpineIndex + 1) (\(Int((progressFraction * 100).rounded()))%)"
            } else {
                label = "Page \(currentPageIndex + 1)"
            }
            bookmarks.append(BookBookmark(title: label, locator: loc))
        }
        scheduleSave()
    }

    public func removeBookmark(_ bookmark: BookBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        scheduleSave()
    }

    public func performSearch(_ query: String) async {
        searchQuery = query
        presentedSearchResult = nil
        searchGeneration &+= 1
        let currentGen = searchGeneration
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, capabilities.supportsSearch else {
            searchResults = []
            activeSearchResultIndex = 0
            isSearching = false
            return
        }

        isSearching = true
        let found: [SearchResult]
        switch engine {
        case .image:
            found = []
        case .pdf(let pdf):
            found = await pdf.search(query: trimmed)
        case .epub(let epub):
            found = await epub.search(query: trimmed)
        }

        guard currentGen == searchGeneration, !Task.isCancelled else { return }
        isSearching = false
        searchResults = found
        activeSearchResultIndex = 0
        presentActiveSearchResult()
    }

    public func nextSearchResult() {
        guard !searchResults.isEmpty else { return }
        activeSearchResultIndex = (activeSearchResultIndex + 1) % searchResults.count
        presentActiveSearchResult()
    }

    public func previousSearchResult() {
        guard !searchResults.isEmpty else { return }
        activeSearchResultIndex = (activeSearchResultIndex - 1 + searchResults.count) % searchResults.count
        presentActiveSearchResult()
    }

    private func presentActiveSearchResult() {
        guard searchResults.indices.contains(activeSearchResultIndex) else { return }
        let result = searchResults[activeSearchResultIndex]
        applyLocator(result.locator)
        presentedSearchResult = result
    }

    // MARK: - Export Data Providers

    public func canExportOriginal(forPage pageIndex: Int) -> Bool {
        switch engine {
        case .image:
            return true
        case .pdf:
            return false
        case .epub(let epub):
            guard epub.package.spine.indices.contains(pageIndex) else { return false }
            return epub.package.spine[pageIndex].directImageAssetPath != nil
        }
    }

    public func originalExportPayload(forPage pageIndex: Int) async throws -> (data: Data, fileExtension: String)? {
        switch engine {
        case .image(let img):
            let data = try await img.rawData(at: pageIndex)
            let ext = img.entry(at: pageIndex)?.fileExtension ?? "png"
            return (data, ext)
        case .pdf:
            return nil
        case .epub(let epub):
            if let direct = try await epub.directOriginalImage(forSpineIndex: pageIndex) {
                return (direct.data, direct.fileExtension)
            }
            return nil
        }
    }

    public func renderExportImage(
        forPage pageIndex: Int,
        pdfDPI: Double = 300,
        backgroundColor: RGBAColor = .white
    ) async throws -> CGImage {
        switch engine {
        case .image(let img):
            return try await img.decodedImage(at: pageIndex)
        case .pdf(let pdf):
            return try await pdf.renderPage(at: pageIndex, dpi: pdfDPI, backgroundColor: backgroundColor)
        case .epub(let epub):
            if let directImg = try await epub.decodedFixedImage(atSpineIndex: pageIndex) {
                return directImg
            }
            if pageIndex == activePageIndex,
               let snapshotHandler = captureWebSnapshotHandler {
                return try await snapshotHandler()
            }
            throw DocumentError.exportFailed("Open this EPUB section in the reader before capturing a rendered snapshot.")
        }
    }

    // MARK: - Internal Helpers

    private func requestNavigation() {
        presentedSearchResult = nil
        currentPDFVerticalFraction = nil
        currentEPUBAtEnd = false
        navigationRequestID &+= 1
    }

    private func replanSpreadsPreservingPosition() {
        let anchorPage = currentPageIndex
        spreads = SpreadPlanner.plan(
            pageCount: totalPages,
            layout: layout,
            coverIsStandalone: coverIsStandalone,
            pairingShift: pairingShift,
            widePageIndices: effectiveWidePages
        )
        currentSpreadIndex = SpreadPlanner.spreadIndex(containingPage: anchorPage, in: spreads)
        if currentPDFVerticalFraction == nil { syncPageIndexFromSpread() }
    }

    private func syncPageIndexFromSpread() {
        if let spread = currentSpread {
            currentPageIndex = spread.primaryIndex
            if metadata.format == .epubFixed, currentEPUBSpineIndex != currentPageIndex {
                currentEPUBSpineIndex = currentPageIndex
                currentEPUBAnchor = nil
            }
        }
    }

    private func triggerPrefetch() {
        let center = currentPageIndex
        let dir = direction
        let count = totalPages
        switch engine {
        case .image(let img):
            Task {
                await prefetchCoordinator.schedulePrefetch(around: center, pageCount: count, direction: dir) { idx in
                    await img.prefetchImageIfNeeded(at: idx)
                }
            }
        case .pdf(let pdf):
            Task {
                await prefetchCoordinator.schedulePrefetch(around: center, pageCount: count, direction: dir) { idx in
                    _ = try? await pdf.renderPage(at: idx, dpi: 144)
                }
            }
        case .epub:
            break
        }
    }

    public func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            await self.persistNow()
        }
    }

    public func persistNow() async {
        saveTask?.cancel()
        saveTask = nil
        let state = DocumentReadingState(
            canonicalPath: identity.canonicalPath,
            title: metadata.title,
            format: metadata.format,
            fileSize: identity.fileSize,
            contentFingerprint: identity.contentFingerprint,
            securityScopedBookmark: identity.securityScopedBookmark,
            lastOpenedAt: Date(),
            locator: currentLocator(),
            direction: direction,
            layout: layout,
            coverIsStandalone: coverIsStandalone,
            pairingShift: pairingShift,
            wideSpreadOverrides: wideSpreadOverrides,
            zoomMode: zoomMode,
            cropWhiteMargins: cropWhiteMargins,
            bookmarks: bookmarks,
            customTypography: usePerDocumentTypography ? typography : nil
        )
        try? await stateStore.saveState(state)
    }
}
