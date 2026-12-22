import CoreGraphics
import Foundation
import Observation

public enum IllustrationSource: Sendable {
    case epub(EPUBDocumentEngine)
    case pdf(PDFDocumentEngine)
}

public struct FootnotePreview: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let title: String?
    public let text: String
    public let targetHref: String
    public let targetAnchor: String?

    public init(title: String?, text: String, targetHref: String, targetAnchor: String?) {
        self.title = title
        self.text = text
        self.targetHref = targetHref
        self.targetAnchor = targetAnchor
    }
}

@MainActor
public final class ActiveSessionRegistry {
    public static let shared = ActiveSessionRegistry()

    private final class WeakBox {
        weak var session: ReaderSession?
        init(_ session: ReaderSession) { self.session = session }
    }

    private var boxes: [ObjectIdentifier: WeakBox] = [:]

    private init() {}

    public func register(_ session: ReaderSession) {
        boxes[ObjectIdentifier(session)] = WeakBox(session)
        pruneDead()
    }

    public func unregister(_ session: ReaderSession) {
        boxes.removeValue(forKey: ObjectIdentifier(session))
        pruneDead()
    }

    public func activeSessions() -> [ReaderSession] {
        pruneDead()
        return boxes.values.compactMap(\.session)
    }

    public func flushAllNow() async {
        let current = activeSessions()
        for session in current {
            await session.persistNow()
        }
    }

    private func pruneDead() {
        boxes = boxes.filter { $0.value.session != nil }
    }
}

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
        didSet {
            if oldValue != direction && !detectedJoins.isEmpty { replanSpreadsPreservingPosition() }
            scheduleSave()
        }
    }
    public var autoJoinSpreads: Bool {
        didSet {
            if oldValue != autoJoinSpreads {
                replanSpreadsPreservingPosition()
                scheduleSave()
            }
        }
    }
    public var layout: ReadingLayout {
        didSet {
            let normalized = Self.normalizeLayout(layout, capabilities: capabilities)
            if layout != normalized {
                layout = normalized
                return
            }
            if oldValue != layout {
                if layout == .webtoon {
                    zoomMode = .fitWidth
                }
                if layout == .doublePage {
                    ensureWidePagesDetected()
                }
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
            guard oldValue != wideSpreadOverrides else { return }
            replanSpreadsPreservingPosition()
            scheduleSave()
        }
    }
    public var zoomMode: ZoomMode {
        didSet { scheduleSave() }
    }
    public var cropWhiteMargins: Bool {
        didSet {
            if cropWhiteMargins && uniformMarginCrop {
                ensureUniformCropComputed()
            }
            scheduleSave()
        }
    }
    public var uniformMarginCrop: Bool {
        didSet {
            if oldValue != uniformMarginCrop {
                if cropWhiteMargins && uniformMarginCrop {
                    ensureUniformCropComputed()
                }
                scheduleSave()
            }
        }
    }
    public private(set) var computedUniformCropRect: CGRect?

    public var imageFilter: ImagePreviewFilter {
        didSet { scheduleSave() }
    }

    public var usePerDocumentTypography: Bool {
        didSet {
            if oldValue != usePerDocumentTypography {
                if !usePerDocumentTypography {
                    isSyncingGlobalTypography = true
                    typography = preferences.data.globalTypography
                    isSyncingGlobalTypography = false
                }
                scheduleSave()
            }
        }
    }
    public var typography: TypographySettings {
        didSet {
            guard !isSyncingGlobalTypography else { return }
            if !usePerDocumentTypography {
                preferences.data.globalTypography = typography
            } else {
                scheduleSave()
            }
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
    public var annotations: [BookAnnotation] = []
    public var searchQuery: String = ""
    public var searchResults: [SearchResult] = []
    public var activeSearchResultIndex: Int = 0
    public private(set) var presentedSearchResult: SearchResult?
    public var presentedFootnote: FootnotePreview?
    public var isDisplayingSupplementalEPUBPage = false
    public var isSearching: Bool = false
    public var selectedSidebarPageIndices: Set<Int> = []
    public var errorBannerMessage: String?

    public private(set) var backHistory: [ReadingLocator] = []
    public private(set) var forwardHistory: [ReadingLocator] = []
    public var canGoBack: Bool { isDisplayingSupplementalEPUBPage || !backHistory.isEmpty }
    public var canGoForward: Bool { !forwardHistory.isEmpty }

    public var preferredPDFRenderDPI: Double = 144

    /// Closure registered by `EPUBWebReaderView` to capture rendered WebKit snapshots for export.
    @ObservationIgnored public var captureWebSnapshotHandler: (@MainActor () async throws -> CGImage)?
    /// Closure registered by `EPUBWebReaderView` to capture the current text selection for highlighting/notes.
    @ObservationIgnored public var captureEPUBSelectionHandler: (@MainActor () async -> (quote: String, textOffset: Int?, textLength: Int?)?)?
    /// Closure registered by `EPUBWebReaderView` to step pages/scroll inside the current reflowable chapter.
    @ObservationIgnored public var clearEPUBSearchHighlightHandler: (@MainActor () -> Void)?
    @ObservationIgnored public var openSupplementalEPUBResourceHandler: (@MainActor (String, String?) -> Bool)?
    @ObservationIgnored public var epubWebStepHandler: (@MainActor (_ delta: Int) -> Bool)?
    @ObservationIgnored public var continuousKeyboardScrollHandler: (@MainActor (_ delta: Int, _ byPage: Bool) -> Bool)? {
        didSet {
            if !isUpdatingContinuousKeyboardHandler {
                continuousKeyboardScrollOwnerID = nil
            }
        }
    }
    @ObservationIgnored private var continuousKeyboardScrollOwnerID: UUID?
    @ObservationIgnored private var isUpdatingContinuousKeyboardHandler = false

    public func registerContinuousKeyboardScrollHandler(
        ownerID: UUID,
        _ handler: @escaping @MainActor (_ delta: Int, _ byPage: Bool) -> Bool
    ) {
        isUpdatingContinuousKeyboardHandler = true
        continuousKeyboardScrollOwnerID = ownerID
        continuousKeyboardScrollHandler = handler
        isUpdatingContinuousKeyboardHandler = false
    }

    public func unregisterContinuousKeyboardScrollHandler(ownerID: UUID) {
        guard continuousKeyboardScrollOwnerID == ownerID else { return }
        isUpdatingContinuousKeyboardHandler = true
        continuousKeyboardScrollOwnerID = nil
        continuousKeyboardScrollHandler = nil
        isUpdatingContinuousKeyboardHandler = false
    }

    @ObservationIgnored private let splitDetector = SplitSpreadDetector()
    private var detectedJoins: [ReadingDirection: Set<Int>] = [:]
    @ObservationIgnored private var autoDetectedWidePages: Set<Int>
    @ObservationIgnored private var hasCompletedWidePageScan = false
    @ObservationIgnored private var wideScanTask: Task<Void, Never>?
    @ObservationIgnored private var uniformCropTask: Task<Void, Never>?
    @ObservationIgnored private let stateStore: ReadingStateStore
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let prefetchCoordinator = PrefetchCoordinator()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var activeSearchTask: Task<[SearchResult], Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private var lastSliderHistoryAt: Date = .distantPast
    @ObservationIgnored private var hasReportedSaveError = false
    @ObservationIgnored private var isSyncingGlobalTypography = false
    @ObservationIgnored nonisolated(unsafe) private var typographyObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let securityScopedURL: URL?
    @ObservationIgnored private let pdfPassword: String?

    public var totalPages: Int {
        switch engine {
        case .image(let img): return img.pageCount
        case .pdf(let pdf): return pdf.pageCount
        case .epub(let epub): return epub.spineCount
        }
    }

    public var illustrationSource: IllustrationSource? {
        switch engine {
        case .epub(let epub): return .epub(epub)
        case .pdf(let pdf): return .pdf(pdf)
        case .image: return nil
        }
    }

    public var effectiveWidePages: Set<Int> {
        var result = autoDetectedWidePages
        for (idx, isWide) in wideSpreadOverrides {
            if isWide { result.insert(idx) } else { result.remove(idx) }
        }
        return result
    }

    private var joinedPairStarts: Set<Int> {
        autoJoinSpreads ? detectedJoins[direction] ?? [] : []
    }

    public func isJoinedSpread(_ spread: PageSpread) -> Bool {
        guard case .pair(let first, _) = spread else { return false }
        return joinedPairStarts.contains(first)
    }

    public var imageCacheBudgetBytes: Int {
        switch engine {
        case .image(let image): image.cache.fullMemoryBudgetBytes
        case .epub(let epub): epub.cache.fullMemoryBudgetBytes
        case .pdf: 0
        }
    }

    public var supportsSplitSpreads: Bool {
        switch engine {
        case .image: true
        case .epub(let epub): epub.isFixedLayout && epub.allFixedPagesArePureImages
        case .pdf: false
        }
    }

    /// Neighbors that could change the current presentation, in logical reading order.
    public func inspectSpreadEdges(_ image: CGImage, at index: Int) async -> [Int] {
        guard autoJoinSpreads, supportsSplitSpreads, !layout.isContinuousScroll else { return [] }
        let result = await splitDetector.inspect(image, at: index, direction: direction)
        guard !Task.isCancelled else { return [] }
        if result.matches != detectedJoins {
            let previous = joinedPairStarts
            detectedJoins = result.matches
            if previous != joinedPairStarts && !layout.isContinuousScroll {
                replanSpreadsPreservingPosition()
            }
        }
        let standalone = layout == .doublePage ? coverIsStandalone != pairingShift : coverIsStandalone
        return result.candidates.filter { neighbor in
            (0..<totalPages).contains(neighbor) && !(standalone && min(index, neighbor) == 0)
        }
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
            guard totalPages > 0 else { return 0 }
            guard totalPages > 1 else { return 1.0 }
            let visibleEnd = currentSpread?.logicalIndices.last ?? currentPageIndex
            return Double(visibleEnd) / Double(totalPages - 1)
        }
    }

    public var isAtEndOfDocument: Bool {
        if metadata.format == .epubReflowable {
            return currentEPUBSpineIndex + 1 >= totalPages && currentEPUBAtEnd
        }
        return currentSpreadIndex + 1 >= spreads.count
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

    public static func open(
        url: URL,
        password: String? = nil,
        stateStore: ReadingStateStore = .shared,
        preferences: AppPreferences = .shared
    ) async throws -> ReaderSession {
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
            let loaded = try await DocumentLoader.open(url: effectiveOpenURL, password: password, includeBookmark: true)
            let saved = await stateStore.state(for: loaded.identity)
            let session = ReaderSession(
                sourceURL: effectiveOpenURL.standardizedFileURL.resolvingSymlinksInPath(),
                loaded: loaded,
                savedState: saved,
                stateStore: stateStore,
                preferences: preferences,
                securityScopedURL: activeScopedURL,
                pdfPassword: password
            )
            let migratedFingerprint = saved.flatMap { state in
                state.canonicalPath == loaded.identity.canonicalPath && state.fingerprintVersion == 1
                    && state.contentFingerprint == loaded.identity.legacyContentFingerprint
                    ? state.contentFingerprint : nil
            }
            await session.persistNow(migratingLegacyFingerprint: migratedFingerprint)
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
        preferences: AppPreferences = .shared,
        securityScopedURL: URL? = nil,
        pdfPassword: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.identity = loaded.identity
        self.metadata = loaded.metadata
        self.capabilities = loaded.capabilities
        self.engine = loaded.engine
        self.toc = loaded.toc
        self.autoDetectedWidePages = loaded.widePageIndices
        self.stateStore = stateStore
        self.preferences = preferences
        self.securityScopedURL = securityScopedURL
        self.pdfPassword = pdfPassword

        let prefs = preferences.data
        self.direction = savedState?.direction ?? loaded.metadata.defaultDirection
        let rawInitialLayout = savedState?.layout ?? (loaded.metadata.format == .epubReflowable ? .singlePage : prefs.defaultLayout)
        let resolvedLayout = Self.normalizeLayout(rawInitialLayout, capabilities: loaded.capabilities)
        self.layout = resolvedLayout
        self.coverIsStandalone = savedState?.coverIsStandalone ?? prefs.defaultCoverStandalone
        self.pairingShift = savedState?.pairingShift ?? false
        self.autoJoinSpreads = savedState?.autoJoinSpreads ?? true
        self.wideSpreadOverrides = savedState?.wideSpreadOverrides ?? [:]
        self.zoomMode = savedState?.zoomMode ?? (resolvedLayout == .webtoon ? .fitWidth : .fitPage)
        self.cropWhiteMargins = savedState?.cropWhiteMargins ?? false
        self.uniformMarginCrop = savedState?.uniformMarginCrop ?? prefs.defaultUniformMarginCrop
        self.imageFilter = savedState?.imageFilter ?? .default
        self.bookmarks = savedState?.bookmarks ?? []
        self.annotations = savedState?.annotations ?? []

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
            widePageIndices: effectiveWidePages,
            joinedPairStarts: joinedPairStarts
        )

        if let savedState {
            applyLocator(savedState.locator, recordHistory: false)
        } else {
            self.currentPageIndex = 0
            self.currentSpreadIndex = 0
            self.currentEPUBSpineIndex = 0
        }

        if self.layout == .doublePage {
            ensureWidePagesDetected()
        }
        if self.cropWhiteMargins && self.uniformMarginCrop {
            ensureUniformCropComputed()
        }

        // Keep global typography reactively synchronized across all open reader sessions.
        typographyObserver = NotificationCenter.default.addObserver(
            forName: AppPreferences.globalTypographyDidChangeNotification,
            object: preferences,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.usePerDocumentTypography else { return }
                let latest = self.preferences.data.globalTypography
                guard self.typography != latest else { return }
                self.isSyncingGlobalTypography = true
                self.typography = latest
                self.isSyncingGlobalTypography = false
            }
        }
    }

    deinit {
        if let typographyObserver {
            NotificationCenter.default.removeObserver(typographyObserver)
        }
        activeSearchTask?.cancel()
        wideScanTask?.cancel()
        uniformCropTask?.cancel()
        let coordinator = prefetchCoordinator
        Task { await coordinator.cancelAll() }
        securityScopedURL?.stopAccessingSecurityScopedResource()
    }

    private static func normalizeLayout(_ layout: ReadingLayout, capabilities: ReaderCapabilities) -> ReadingLayout {
        if !capabilities.supportsWebtoon && layout == .webtoon {
            return capabilities.supportsContinuous ? .continuous : .singlePage
        }
        if !capabilities.supportsContinuous && layout == .continuous {
            return .singlePage
        }
        if !capabilities.supportsDoublePage && layout == .doublePage {
            return .singlePage
        }
        return layout
    }

    // MARK: - Navigation & History

    public func nextPage() {
        if returnFromSupplementalEPUBPage() { return }
        if metadata.format == .epubReflowable {
            if epubWebStepHandler?(1) != true { nextChapter() }
            return
        }
        guard !spreads.isEmpty, currentSpreadIndex + 1 < spreads.count else { return }
        moveToSpread(currentSpreadIndex + 1)
    }

    public func previousPage() {
        if returnFromSupplementalEPUBPage() { return }
        if metadata.format == .epubReflowable {
            if epubWebStepHandler?(-1) != true { previousChapter(goToEnd: true) }
            return
        }
        guard !spreads.isEmpty, currentSpreadIndex > 0 else { return }
        moveToSpread(currentSpreadIndex - 1)
    }

    private func moveToSpread(_ index: Int) {
        currentSpreadIndex = index
        syncPageIndexFromSpread()
        requestNavigation()
        triggerPrefetch()
        scheduleSave()
    }

    public func nextChapter() {
        guard currentEPUBSpineIndex + 1 < totalPages else { return }
        moveToEPUBSection(currentEPUBSpineIndex + 1)
    }

    public func previousChapter(goToEnd: Bool = false) {
        guard currentEPUBSpineIndex > 0 else { return }
        moveToEPUBSection(currentEPUBSpineIndex - 1, progression: goToEnd ? 1 : 0)
    }

    private func moveToEPUBSection(_ index: Int, progression: Double = 0) {
        currentEPUBSpineIndex = index
        currentPageIndex = index
        currentEPUBAnchor = nil
        currentEPUBTextOffset = nil
        currentEPUBProgression = progression
        currentEPUBPageLabel = ""
        requestNavigation()
        scheduleSave()
    }

    public func goBack() {
        if returnFromSupplementalEPUBPage() { return }
        guard let target = backHistory.popLast() else { return }
        forwardHistory.append(currentLocator())
        applyLocator(target, recordHistory: false)
    }

    public func goForward() {
        guard let target = forwardHistory.popLast() else { return }
        backHistory.append(currentLocator())
        applyLocator(target, recordHistory: false)
    }

    private func pushBackHistory(_ locator: ReadingLocator) {
        if let last = backHistory.last, last.isEquivalent(to: locator) {
            return
        }
        backHistory.append(locator)
        if backHistory.count > 50 {
            backHistory.removeFirst(backHistory.count - 50)
        }
        forwardHistory.removeAll()
    }

    /// Updates page/spread position from passive Continuous Scroll without bumping `navigationRequestID`.
    public func updateVisiblePageFromScroll(_ pageIndex: Int) {
        let clamped = clampedPageIndex(pageIndex)
        guard clamped != currentPageIndex else { return }
        setPagePosition(clamped)
        if metadata.format == .pdf {
            currentPDFVerticalFraction = nil
            presentedSearchResult = nil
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

    public func jumpToPage(_ pageIndex: Int, recordHistory: Bool = true) {
        let clamped = clampedPageIndex(pageIndex)
        if recordHistory && abs(clamped - activePageIndex) > 1 {
            pushBackHistory(currentLocator())
        }
        if metadata.format == .epubReflowable {
            moveToEPUBSection(clamped)
            return
        }
        setPagePosition(clamped)
        requestNavigation()
        triggerPrefetch()
        scheduleSave()
    }

    public func jumpToProgress(_ fraction: Double) {
        let clamped = fraction.isFinite ? min(1.0, max(0.0, fraction)) : 0.0
        guard totalPages > 0 else { return }
        let now = Date()
        if now.timeIntervalSince(lastSliderHistoryAt) > 1.5 {
            pushBackHistory(currentLocator())
            lastSliderHistoryAt = now
        }
        if metadata.format == .epubReflowable {
            let exact = clamped * Double(totalPages)
            let spine = min(totalPages - 1, Int(exact))
            moveToEPUBSection(spine, progression: exact - Double(spine))
            return
        }
        let targetPage = Int((clamped * Double(max(0, totalPages - 1))).rounded())
        jumpToPage(targetPage, recordHistory: false)
    }

    public func applyLocator(_ locator: ReadingLocator, recordHistory: Bool = true) {
        if recordHistory && !locator.isEquivalent(to: currentLocator()) {
            pushBackHistory(currentLocator())
        }
        switch locator {
        case .image(let assetID, let fallbackIndex):
            if case .image(let img) = engine {
                let idx = img.resolvePageIndex(for: .image(assetID: assetID, fallbackIndex: fallbackIndex))
                jumpToPage(idx, recordHistory: false)
            }
        case .pdf(let pageIndex, let verticalFraction):
            jumpToPage(pageIndex, recordHistory: false)
            if let verticalFraction, verticalFraction.isFinite {
                currentPDFVerticalFraction = min(1, max(0, verticalFraction))
            }
        case .epub(let resourceHref, let anchor, let textOffset, let progression):
            // Older saved positions could contain both the last navigation anchor and a later text position.
            applyEPUBLocation(resourceHref, anchor: textOffset == nil ? anchor : nil,
                              textOffset: textOffset, progression: progression, recordHistory: false)
        }
    }

    @discardableResult
    public func followEPUBLink(to resourceHref: String, anchor: String?) -> Bool {
        if applyEPUBLocation(resourceHref, anchor: anchor, textOffset: nil, progression: nil, recordHistory: true) {
            return true
        }
        return openSupplementalEPUBResourceHandler?(resourceHref, anchor) ?? false
    }

    @discardableResult
    public func returnFromSupplementalEPUBPage() -> Bool {
        guard isDisplayingSupplementalEPUBPage else { return false }
        requestNavigation()
        return true
    }

    @discardableResult
    private func applyEPUBLocation(
        _ resourceHref: String,
        anchor: String?,
        textOffset: Int?,
        progression: Double?,
        recordHistory: Bool
    ) -> Bool {
        guard case .epub(let epub) = engine, let index = epub.spineIndex(forHref: resourceHref) else { return false }
        if recordHistory {
            pushBackHistory(currentLocator())
        }
        jumpToPage(index, recordHistory: false)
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
            guard epub.spineCount > 0 else {
                return .epub(resourceHref: "", anchor: nil, textOffset: nil, progression: 0)
            }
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

    // MARK: - View, Pairing, Crop & Filter Controls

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

    public func ensureWidePagesDetected() {
        guard !hasCompletedWidePageScan, wideScanTask == nil else { return }
        wideScanTask = Task { [weak self] in
            guard let self else { return }
            let detected: Set<Int>
            switch self.engine {
            case .image(let img):
                detected = await img.detectWidePages()
            case .pdf(let pdf):
                detected = await pdf.detectWidePages()
            case .epub(let epub):
                detected = epub.isFixedLayout ? await epub.detectWideFixedPages() : []
            }
            guard !Task.isCancelled else { return }
            self.hasCompletedWidePageScan = true
            self.wideScanTask = nil
            if !detected.isSubset(of: self.autoDetectedWidePages) {
                self.autoDetectedWidePages.formUnion(detected)
                self.replanSpreadsPreservingPosition()
            }
        }
    }

    public func ensureUniformCropComputed() {
        guard computedUniformCropRect == nil, uniformCropTask == nil else { return }
        let total = totalPages
        guard total > 0 else { return }
        let sampleCount = min(12, total)
        let indices: [Int]
        if sampleCount == total {
            indices = Array(0..<total)
        } else {
            indices = (0..<sampleCount).map { i in
                Int((Double(i) / Double(max(1, sampleCount - 1))) * Double(total - 1))
            }
        }
        uniformCropTask = Task { [weak self] in
            guard let self else { return }
            let rect: CGRect?
            switch self.engine {
            case .image(let img):
                rect = await img.computeUniformWhiteMarginCropRect(sampleIndices: indices)
            case .pdf(let pdf):
                rect = await pdf.computeUniformWhiteMarginCropRect(sampleIndices: indices)
            case .epub:
                rect = nil
            }
            guard !Task.isCancelled else { return }
            self.uniformCropTask = nil
            self.computedUniformCropRect = rect
        }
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
            typography.fontSize = TypographySettings.default.fontSize
            return
        }
        guard capabilities.supportsZoom else { return }
        zoomMode = (layout == .webtoon) ? .fitWidth : .fitPage
    }

    // MARK: - Bookmarks, Annotations & Search

    public var isCurrentLocationBookmarked: Bool {
        let loc = currentLocator()
        return bookmarks.contains { $0.locator.isEquivalent(to: loc) }
    }

    public func toggleBookmark() {
        let loc = currentLocator()
        if let existingIdx = bookmarks.firstIndex(where: { $0.locator.isEquivalent(to: loc) }) {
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

    /// Toggles a bookmark for a specific page without moving the reader viewport.
    public func toggleBookmark(forPage pageIndex: Int) {
        let clamped = clampedPageIndex(pageIndex)
        let loc: ReadingLocator
        let label: String
        switch engine {
        case .image(let img):
            loc = img.locator(forPage: clamped)
            label = "Page \(clamped + 1)"
        case .pdf:
            loc = .pdf(pageIndex: clamped, verticalFraction: nil)
            label = "Page \(clamped + 1)"
        case .epub(let epub):
            guard let href = epub.spineHref(at: clamped) else { return }
            loc = .epub(resourceHref: href, anchor: nil, textOffset: nil, progression: 0)
            label = "Section \(clamped + 1)"
        }
        if let existingIdx = bookmarks.firstIndex(where: { $0.locator.isEquivalent(to: loc) }) {
            bookmarks.remove(at: existingIdx)
        } else {
            bookmarks.append(BookBookmark(title: label, locator: loc))
        }
        scheduleSave()
    }

    public func updateBookmark(_ id: UUID, title: String, note: String?) {
        guard let idx = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            bookmarks[idx].title = trimmedTitle
        }
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks[idx].note = (trimmedNote?.isEmpty == false) ? trimmedNote : nil
        scheduleSave()
    }

    public func removeBookmark(_ bookmark: BookBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        scheduleSave()
    }

    @discardableResult
    public func addAnnotation(
        locator: ReadingLocator? = nil,
        quote: String,
        note: String = "",
        color: AnnotationColor = .yellow,
        chapterTitle: String? = nil,
        textOffset: Int? = nil,
        textLength: Int? = nil
    ) -> BookAnnotation {
        let resolvedLocator = locator ?? currentLocator()
        let annotation = BookAnnotation(
            locator: resolvedLocator,
            quote: quote,
            note: note,
            color: color,
            chapterTitle: chapterTitle ?? currentChapterTitle(),
            textOffset: textOffset,
            textLength: textLength
        )
        annotations.insert(annotation, at: 0)
        scheduleSave()
        return annotation
    }

    public func updateAnnotation(_ id: UUID, note: String, color: AnnotationColor) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[idx].note = note
        annotations[idx].color = color
        annotations[idx].updatedAt = Date()
        scheduleSave()
    }

    public func removeAnnotation(_ annotation: BookAnnotation) {
        annotations.removeAll { $0.id == annotation.id }
        scheduleSave()
    }

    public func exportAnnotationsMarkdown() -> String {
        AnnotationExporter.exportMarkdown(
            metadata: metadata,
            annotations: annotations,
            bookmarks: bookmarks
        )
    }

    public func currentChapterTitle() -> String? {
        if metadata.format.isEPUB, case .epub(let epub) = engine,
           let href = epub.spineHref(at: activePageIndex) {
            return findTOCTitle(in: toc) { loc in
                if case .epub(let tocHref, _, _, _) = loc { return tocHref == href }
                return false
            } ?? "Section \(activePageIndex + 1)"
        }
        let pageIdx = currentPageIndex
        return findTOCTitle(in: toc) { loc in
            loc.pageIndex == pageIdx
        } ?? "Page \(pageIdx + 1)"
    }

    private func findTOCTitle(in items: [TOCItem], matching predicate: (ReadingLocator) -> Bool) -> String? {
        for item in items {
            if predicate(item.locator) { return item.title }
            if let child = findTOCTitle(in: item.children, matching: predicate) { return child }
        }
        return nil
    }

    public func cancelSearch() {
        searchGeneration &+= 1
        activeSearchTask?.cancel()
        activeSearchTask = nil
        isSearching = false
        searchResults = []
        activeSearchResultIndex = 0
        presentedSearchResult = nil
        clearEPUBSearchHighlightHandler?()
    }

    public func performSearch(_ query: String) async {
        guard !Task.isCancelled else { return }
        activeSearchTask?.cancel()
        activeSearchTask = nil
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
        let engineKind = engine
        let task = Task<[SearchResult], Never> {
            switch engineKind {
            case .image:
                return []
            case .pdf(let pdf):
                return await pdf.search(query: trimmed)
            case .epub(let epub):
                return await epub.search(query: trimmed)
            }
        }
        activeSearchTask = task
        let found = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard currentGen == searchGeneration else { return }
        activeSearchTask = nil
        guard !Task.isCancelled else {
            isSearching = false
            return
        }
        isSearching = false
        searchResults = found
        activeSearchResultIndex = 0
        presentActiveSearchResult()
    }

    public func selectSearchResult(at index: Int) {
        guard searchResults.indices.contains(index) else { return }
        activeSearchResultIndex = index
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
        applyLocator(result.locator, recordHistory: true)
        presentedSearchResult = result
    }

    // MARK: - Export Data Providers & Technical Inspector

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

    public func originalFileExtension(forPage pageIndex: Int) -> String? {
        switch engine {
        case .image(let img):
            return img.entry(at: pageIndex)?.fileExtension
        case .pdf:
            return nil
        case .epub(let epub):
            guard epub.package.spine.indices.contains(pageIndex),
                  let path = epub.package.spine[pageIndex].directImageAssetPath else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            return ext.isEmpty ? nil : ext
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

    public var supportsRangeExport: Bool {
        if case .epub(let epub) = engine {
            return metadata.format == .epubFixed && epub.package.spine.contains { $0.directImageAssetPath != nil }
        }
        return capabilities.supportsRenderedExport
    }

    public func validateRangeExport(_ pageIndices: [Int]) throws {
        guard !pageIndices.isEmpty,
              pageIndices.allSatisfy({ (0..<totalPages).contains($0) }) else {
            throw DocumentError.exportFailed("Invalid page range.")
        }
        guard supportsRangeExport else {
            throw DocumentError.exportFailed("This EPUB supports exporting only the visible reading area.")
        }
        if case .epub(let epub) = engine,
           let unavailable = pageIndices.first(where: { epub.package.spine[$0].directImageAssetPath == nil }) {
            throw DocumentError.exportFailed("Page \(unavailable + 1) requires a WebKit snapshot. Open it separately to export the visible area.")
        }
    }

    public func canRenderExport(forPage pageIndex: Int) -> Bool {
        guard capabilities.supportsRenderedExport, (0..<totalPages).contains(pageIndex) else { return false }
        if case .epub(let epub) = engine {
            return epub.package.spine[pageIndex].directImageAssetPath != nil
                || (pageIndex == activePageIndex && captureWebSnapshotHandler != nil && !isDisplayingSupplementalEPUBPage)
        }
        return true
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
            if pageIndex == activePageIndex, !isDisplayingSupplementalEPUBPage,
               let snapshotHandler = captureWebSnapshotHandler {
                return try await snapshotHandler()
            }
            throw DocumentError.exportFailed("Open this EPUB section in the reader before capturing a rendered snapshot.")
        }
    }

    public func inspectDocumentInfo() async -> DocumentTechnicalInfo {
        let pageIdx = activePageIndex
        var dimsText: String?
        var colorSpace: String?
        var codec: String?
        var pageByteSize: UInt64?
        var isWide: Bool?
        var epubVersion: String?
        var fonts: [String] = []

        switch engine {
        case .image(let img):
            if let entry = img.entry(at: pageIdx) {
                pageByteSize = entry.byteSize
                codec = entry.fileExtension.uppercased()
            }
            if let tech = await img.technicalInfo(at: pageIdx) {
                dimsText = "\(tech.dimensions.width) × \(tech.dimensions.height) px"
                colorSpace = tech.colorSpaceName
                if let techCodec = tech.codecName { codec = techCodec }
                isWide = tech.dimensions.isWideSpread || effectiveWidePages.contains(pageIdx)
            }
        case .pdf(let pdf):
            if let pt = try? await pdf.pageSizePoints(at: pageIdx) {
                let inchesW = String(format: "%.2f", pt.width / 72.0)
                let inchesH = String(format: "%.2f", pt.height / 72.0)
                dimsText = "\(Int(pt.width.rounded())) × \(Int(pt.height.rounded())) pt (\(inchesW)\" × \(inchesH)\")"
                isWide = (pt.height > 0 && pt.width / pt.height >= 1.2) || effectiveWidePages.contains(pageIdx)
            }
            codec = "PDF Vector / Embedded Streams"
            colorSpace = "PDF Device / ICC"
        case .epub(let epub):
            epubVersion = epub.package.epubVersion ?? "EPUB"
            fonts = epub.embeddedFonts()
            if let dims = await epub.fixedImageDimensions(atSpineIndex: pageIdx) {
                dimsText = "\(dims.width) × \(dims.height) px"
                isWide = dims.isWideSpread || effectiveWidePages.contains(pageIdx)
            }
            if let direct = try? await epub.directOriginalImage(forSpineIndex: pageIdx) {
                pageByteSize = UInt64(direct.data.count)
                codec = direct.fileExtension.uppercased()
                if let tech = ImageDecoder.inspectImageInfo(data: direct.data) {
                    colorSpace = tech.colorSpaceName
                }
            }
        }

        return DocumentTechnicalInfo(
            title: metadata.title,
            author: metadata.author,
            series: metadata.series,
            volume: metadata.volume,
            language: metadata.language,
            format: metadata.format,
            canonicalPath: identity.canonicalPath,
            fileSizeBytes: identity.fileSize,
            modificationTimestamp: identity.modificationTimestamp,
            pageCount: totalPages,
            currentPageLabel: positionStatusLabel,
            currentPageDimensions: dimsText,
            currentPageColorSpace: colorSpace,
            currentPageCodec: codec,
            currentPageByteSize: pageByteSize,
            isCurrentPageWide: isWide,
            epubVersion: epubVersion,
            epubEmbeddedFonts: fonts
        )
    }

    // MARK: - Internal Helpers

    private func clampedPageIndex(_ index: Int) -> Int {
        min(max(0, index), max(0, totalPages - 1))
    }

    private func setPagePosition(_ index: Int) {
        currentPageIndex = index
        currentSpreadIndex = SpreadPlanner.spreadIndex(containingPage: index, in: spreads)
        if metadata.format == .epubFixed {
            currentEPUBSpineIndex = index
            currentEPUBAnchor = nil
        }
    }

    private func requestNavigation() {
        isDisplayingSupplementalEPUBPage = false
        presentedSearchResult = nil
        presentedFootnote = nil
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
            widePageIndices: effectiveWidePages,
            joinedPairStarts: joinedPairStarts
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
        let pdfDPI = preferredPDFRenderDPI
        let prefetch: @Sendable (Int) async -> Void
        switch engine {
        case .image(let img):
            guard layout.isContinuousScroll else { return } // Paged canvas prepares adjacent spreads.
            prefetch = { await img.prefetchImageIfNeeded(at: $0) }
        case .pdf(let pdf):
            prefetch = { _ = try? await pdf.renderPage(at: $0, dpi: pdfDPI) }
        case .epub(let epub):
            guard layout.isContinuousScroll, metadata.format == .epubFixed, epub.allFixedPagesArePureImages else { return }
            prefetch = { await epub.prefetchFixedImageIfNeeded(atSpineIndex: $0) }
        }
        Task {
            await prefetchCoordinator.schedulePrefetch(around: center, pageCount: count, direction: dir, loader: prefetch)
        }
    }

    public func flushPreferencesNow() {
        preferences.flushNow()
    }

    public func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            await self.persistNow()
        }
    }

    public func persistNow(migratingLegacyFingerprint: String? = nil) async {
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
            autoJoinSpreads: autoJoinSpreads,
            wideSpreadOverrides: wideSpreadOverrides,
            zoomMode: zoomMode,
            cropWhiteMargins: cropWhiteMargins,
            uniformMarginCrop: uniformMarginCrop,
            imageFilter: imageFilter,
            bookmarks: bookmarks,
            annotations: annotations,
            customTypography: usePerDocumentTypography ? typography : nil,
            progressFraction: progressFraction,
            positionSummary: positionStatusLabel
        )
        do {
            try await stateStore.saveState(state, migratingLegacyFingerprint: migratingLegacyFingerprint)
            hasReportedSaveError = false
        } catch {
            if !hasReportedSaveError {
                hasReportedSaveError = true
                errorBannerMessage = "Unable to save reading state: \(error.localizedDescription)"
            }
        }
    }
}
