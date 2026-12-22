import CoreGraphics
import Foundation

extension ReaderSession {
    // MARK: - Split Spread Edge Detection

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
            applyEPUBLocation(
                resourceHref,
                anchor: textOffset == nil ? anchor : nil,
                textOffset: textOffset,
                progression: progression,
                recordHistory: false
            )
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

    // MARK: - View, Pairing, Crop & Zoom Controls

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

    // MARK: - Internal Helpers

    func clampedPageIndex(_ index: Int) -> Int {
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

    func replanSpreadsPreservingPosition() {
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
}
