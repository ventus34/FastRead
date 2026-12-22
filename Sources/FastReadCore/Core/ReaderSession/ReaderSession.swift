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
    public let preferences: AppPreferences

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
    public internal(set) var computedUniformCropRect: CGRect?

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
    public internal(set) var currentEPUBAtEnd = false
    public internal(set) var currentPDFVerticalFraction: Double?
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
    public internal(set) var presentedSearchResult: SearchResult?
    public var presentedFootnote: FootnotePreview?
    public var isDisplayingSupplementalEPUBPage = false
    public var isSearching: Bool = false
    public var selectedSidebarPageIndices: Set<Int> = []
    public var errorBannerMessage: String?

    public internal(set) var backHistory: [ReadingLocator] = []
    public internal(set) var forwardHistory: [ReadingLocator] = []
    public var canGoBack: Bool { isDisplayingSupplementalEPUBPage || !backHistory.isEmpty }
    public var canGoForward: Bool { !forwardHistory.isEmpty }

    public var preferredPDFRenderDPI: Double = 144

    /// Closure registered by `EPUBWebReaderView` to capture rendered WebKit snapshots for export.
    @ObservationIgnored public var captureWebSnapshotHandler: (@MainActor () async throws -> CGImage)?
    /// Closure registered by `EPUBWebReaderView` to capture the current text selection for highlighting/notes.
    @ObservationIgnored public var captureEPUBSelectionHandler: (@MainActor () async -> (quote: String, textOffset: Int?, textLength: Int?)?)?
    /// Closure registered by `EPUBWebReaderView` to clear active search highlight in WebKit.
    @ObservationIgnored public var clearEPUBSearchHighlightHandler: (@MainActor () -> Void)?
    @ObservationIgnored public var openSupplementalEPUBResourceHandler: (@MainActor (String, String?) -> Bool)?
    /// Closure registered by `EPUBWebReaderView` to step pages/scroll inside the current reflowable chapter.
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

    @ObservationIgnored let splitDetector = SplitSpreadDetector()
    var detectedJoins: [ReadingDirection: Set<Int>] = [:]
    @ObservationIgnored var autoDetectedWidePages: Set<Int>
    @ObservationIgnored var hasCompletedWidePageScan = false
    @ObservationIgnored var wideScanTask: Task<Void, Never>?
    @ObservationIgnored var uniformCropTask: Task<Void, Never>?
    @ObservationIgnored private let stateStore: ReadingStateStore
    @ObservationIgnored let prefetchCoordinator = PrefetchCoordinator()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var persistGeneration: UInt64 = 0
    @ObservationIgnored var activeSearchTask: Task<[SearchResult], Never>?
    @ObservationIgnored var searchGeneration: UInt64 = 0
    @ObservationIgnored var lastSliderHistoryAt: Date = .distantPast
    @ObservationIgnored private var hasReportedSaveError = false
    @ObservationIgnored private var isSyncingGlobalTypography = false
    @ObservationIgnored nonisolated(unsafe) private var typographyObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let securityScopedURL: URL?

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

    var joinedPairStarts: Set<Int> {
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
            let recoveryNotice = await stateStore.consumeRecoveryNotice()
            let session = ReaderSession(
                sourceURL: effectiveOpenURL.standardizedFileURL.resolvingSymlinksInPath(),
                loaded: loaded,
                savedState: saved,
                stateStore: stateStore,
                preferences: preferences,
                securityScopedURL: activeScopedURL
            )
            if let recoveryNotice {
                session.errorBannerMessage = recoveryNotice
            }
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
        self.preferences = preferences
        self.securityScopedURL = securityScopedURL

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
        persistGeneration &+= 1
        let currentGen = persistGeneration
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
            guard currentGen == persistGeneration else { return }
            hasReportedSaveError = false
        } catch {
            guard currentGen == persistGeneration else { return }
            if !hasReportedSaveError {
                hasReportedSaveError = true
                errorBannerMessage = "Unable to save reading state: \(error.localizedDescription)"
            }
        }
    }
}
