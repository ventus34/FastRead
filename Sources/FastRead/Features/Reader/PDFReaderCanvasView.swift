@preconcurrency import AppKit
import FastReadCore
import SwiftUI

private struct RenderedPDFPage {
    let image: NSImage
    let pointSize: CGSize
    let renderedDPI: Int
}

struct PDFReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let isLoupeActive: Bool
    let onExportPage: (Int) -> Void
    let onExportCurrentSpread: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var renderedPages: [Int: RenderedPDFPage] = [:]
    @State private var croppedPages: [Int: NSImage] = [:]
    @State private var cropRects: [Int: CGRect] = [:]
    @State private var inFlightDPI: [Int: Int] = [:]
    @State private var renderTasks: [Int: Task<Void, Never>] = [:]
    @State private var failedPages: Set<Int> = []
    @State private var visiblePageIndices: Set<Int> = []
    @State private var isProgrammaticScrolling = false
    @State private var programmaticScrollResetTask: Task<Void, Never>?
    @State private var liveMagnification: CGFloat = 1.0
    @State private var viewportSize: CGSize = CGSize(width: 900, height: 700)
    @State private var hoverPoint: CGPoint?
    @State private var pageFrames: [Int: CGRect] = [:]

    private let preferences = AppPreferences.shared

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(nsColor: .windowBackgroundColor)

                if session.layout.isContinuousScroll {
                    continuousScrollView(viewportSize: geo.size)
                } else if let spread = session.currentSpread {
                    pagedSpreadView(spread, viewportSize: geo.size)
                }

                if isLoupeActive,
                   let hoverPoint,
                   let target = loupeTarget(at: hoverPoint) {
                    LoupeOverlayView(
                        cursorPoint: hoverPoint,
                        viewportSize: geo.size,
                        target: target
                    )
                }
            }
            .coordinateSpace(name: "PDFCanvasSpace")
            .onAppear { viewportSize = geo.size }
            .onChange(of: geo.size) { _, newSize in viewportSize = newSize }
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc): hoverPoint = loc
                case .ended: hoverPoint = nil
                }
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        liveMagnification = max(0.25, min(4.0, value))
                    }
                    .onEnded { value in
                        let currentScale = currentEffectiveZoomScale(viewportSize: geo.size)
                        let next = max(0.25, min(5.0, currentScale * value))
                        session.zoomMode = .custom(next)
                        liveMagnification = 1.0
                    }
            )
        }
        .onChange(of: session.currentSpreadIndex) { _, _ in
            if !session.layout.isContinuousScroll {
                pageFrames.removeAll()
                preloadVisible()
            }
        }
        .onChange(of: session.spreads) { _, _ in
            if !session.layout.isContinuousScroll {
                pageFrames.removeAll()
                preloadVisible()
            }
        }
        .onChange(of: session.layout) { _, _ in
            pageFrames.removeAll()
            preloadVisible()
        }
        .onChange(of: session.zoomMode) { _, _ in
            refreshForTargetDPI()
        }
        .onChange(of: displayScale) { _, _ in
            refreshForTargetDPI()
        }
        .onChange(of: session.cropWhiteMargins) { _, enabled in
            croppedPages.removeAll()
            if enabled {
                if session.uniformMarginCrop {
                    session.ensureUniformCropComputed()
                } else {
                    computeMissingCropRectsForLoaded()
                }
            }
            preloadVisible()
        }
        .onChange(of: session.uniformMarginCrop) { _, _ in
            croppedPages.removeAll()
            if session.cropWhiteMargins {
                if session.uniformMarginCrop {
                    session.ensureUniformCropComputed()
                } else {
                    computeMissingCropRectsForLoaded()
                }
            }
        }
        .onChange(of: session.computedUniformCropRect) { _, _ in
            if session.cropWhiteMargins && session.uniformMarginCrop {
                croppedPages.removeAll()
                rebuildCroppedCacheForLoaded()
            }
        }
        .task {
            preloadVisible()
        }
        .onDisappear {
            for task in renderTasks.values { task.cancel() }
            renderTasks.removeAll()
        }
    }

    private func pagedSpreadView(_ spread: PageSpread, viewportSize: CGSize) -> some View {
        let indices = spread.visualIndices(direction: session.direction)
        let width = indices.count == 2 ? (viewportSize.width - 32) / 2 : viewportSize.width - 20
        let availableSize = CGSize(width: max(120, width), height: max(120, viewportSize.height - 20))
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                HStack(spacing: 8) {
                    ForEach(indices, id: \.self) { idx in
                        pdfPageView(pageIndex: idx, availableSize: availableSize, livePinchScale: liveMagnification)
                            .id(idx)
                    }
                }
                .frame(minWidth: viewportSize.width, minHeight: viewportSize.height)
                .background {
                    ScrollViewPanHelper(
                        isPagedMode: true,
                        clickEdgesToTurnPages: preferences.data.clickEdgesToTurnPages,
                        onSpatialStep: { left in session.navigateSpatial(left: left) },
                        onDoubleClick: { toggleDoubleClickZoom() }
                    )
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                }
            }
            .onAppear { scrollPagedToPosition(proxy: proxy) }
            .onChange(of: session.navigationRequestID) { _, _ in
                scrollPagedToPosition(proxy: proxy)
            }
            .onChange(of: currentPageIsRendered) { _, rendered in
                if rendered { scrollPagedToPosition(proxy: proxy) }
            }
        }
    }

    private func continuousScrollView(viewportSize: CGSize) -> some View {
        let isWebtoon = session.layout == .webtoon
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: isWebtoon ? 0 : 14) {
                    ForEach(0..<session.totalPages, id: \.self) { idx in
                        pdfPageView(
                            pageIndex: idx,
                            availableSize: CGSize(
                                width: isWebtoon ? max(120, viewportSize.width) : max(120, viewportSize.width - 32),
                                height: max(200, viewportSize.height)
                            ),
                            livePinchScale: liveMagnification
                        )
                        .id(idx)
                        .onAppear {
                            visiblePageIndices.insert(idx)
                            renderIfNeeded(pageIndex: idx)
                            pruneCache(around: idx)
                            if !isProgrammaticScrolling, let topVisible = visiblePageIndices.min() {
                                session.updateVisiblePageFromScroll(topVisible)
                            }
                        }
                        .onDisappear {
                            visiblePageIndices.remove(idx)
                            pageFrames.removeValue(forKey: idx)
                            pruneCache(around: session.currentPageIndex)
                            if !isProgrammaticScrolling, let topVisible = visiblePageIndices.min() {
                                session.updateVisiblePageFromScroll(topVisible)
                            }
                        }
                    }
                }
                .frame(minWidth: viewportSize.width)
                .padding(.vertical, isWebtoon ? 0 : 12)
                .background {
                    ContinuousScrollKeyboardTarget(session: session)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
                .background {
                    ScrollViewPanHelper(
                        isPagedMode: false,
                        clickEdgesToTurnPages: false,
                        onSpatialStep: { _ in },
                        onDoubleClick: { toggleDoubleClickZoom() }
                    )
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                scrollContinuous(proxy: proxy, to: session.currentPageIndex)
            }
            .onChange(of: session.navigationRequestID) { _, _ in
                scrollContinuous(proxy: proxy, to: session.currentPageIndex)
            }
            .onChange(of: currentPageIsRendered) { _, rendered in
                if rendered && pdfPositionAnchor != nil {
                    scrollContinuous(proxy: proxy, to: session.currentPageIndex)
                }
            }
            .onDisappear {
                visiblePageIndices.removeAll()
                programmaticScrollResetTask?.cancel()
            }
        }
    }

    private func scrollContinuous(proxy: ScrollViewProxy, to pageIndex: Int) {
        programmaticScrollResetTask?.cancel()
        isProgrammaticScrolling = true
        renderIfNeeded(pageIndex: pageIndex)
        pruneCache(around: pageIndex)
        proxy.scrollTo(pageIndex, anchor: pdfPositionAnchor ?? .top)
        programmaticScrollResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            isProgrammaticScrolling = false
        }
    }

    private var currentPageIsRendered: Bool {
        renderedPages[session.currentPageIndex] != nil
    }

    private var pdfPositionAnchor: UnitPoint? {
        guard let vertical = session.currentPDFVerticalFraction else { return nil }
        let horizontal = session.presentedSearchResult?.pdfHighlightRects.first?.midX ?? 0.5
        return UnitPoint(x: horizontal, y: CGFloat(vertical))
    }

    private func scrollPagedToPosition(proxy: ScrollViewProxy) {
        if let pdfPositionAnchor {
            proxy.scrollTo(session.currentPageIndex, anchor: pdfPositionAnchor)
        }
    }

    @ViewBuilder
    private func pdfPageView(pageIndex: Int, availableSize: CGSize, livePinchScale: CGFloat) -> some View {
        if let entry = renderedPages[pageIndex] {
            let displayImage = (session.cropWhiteMargins ? croppedPages[pageIndex] : nil) ?? entry.image
            let effectivePointSize = croppedPointSize(entry: entry, pageIndex: pageIndex)
            let baseSize = computeTargetSize(pointSize: effectivePointSize, availableSize: availableSize)
            let size = CGSize(width: baseSize.width * livePinchScale, height: baseSize.height * livePinchScale)
            Image(nsImage: displayImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
                .applyImagePreviewFilter(session.imageFilter)
                .overlay {
                    if !session.cropWhiteMargins,
                       let result = session.presentedSearchResult,
                       result.locator.pageIndex == pageIndex {
                        searchHighlight(rects: result.pdfHighlightRects, pageSize: size)
                    }
                }
                .shadow(color: .black.opacity(session.layout == .webtoon ? 0 : 0.15), radius: 4, y: 1)
                .background(
                    GeometryReader { pageGeo in
                        Color.clear
                            .onAppear {
                                if isLoupeActive || !session.layout.isContinuousScroll {
                                    pageFrames[pageIndex] = pageGeo.frame(in: .named("PDFCanvasSpace"))
                                }
                            }
                            .onChange(of: pageGeo.frame(in: .named("PDFCanvasSpace"))) { _, newFrame in
                                if isLoupeActive || !session.layout.isContinuousScroll {
                                    pageFrames[pageIndex] = newFrame
                                }
                            }
                            .onChange(of: isLoupeActive) { _, active in
                                if active {
                                    pageFrames[pageIndex] = pageGeo.frame(in: .named("PDFCanvasSpace"))
                                }
                            }
                    }
                )
                .contextMenu {
                    Button("Export Rendered Page…") { onExportPage(pageIndex) }
                    Button("Export Spread…") { onExportCurrentSpread() }
                    Divider()
                    Button("Copy Rendered Page to Clipboard") {
                        copyPage(pageIndex: pageIndex)
                    }
                    Button(session.effectiveWidePages.contains(pageIndex) ? "Treat as Normal Page" : "Treat as Wide Spread") {
                        session.toggleWideSpreadOverride(for: pageIndex)
                    }
                    Button("Toggle Bookmark") {
                        session.toggleBookmark(forPage: pageIndex)
                    }
                }
        } else if failedPages.contains(pageIndex) {
            VStack(spacing: 8) {
                Image(systemName: "doc.questionmark")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Unable to render page \(pageIndex + 1)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    failedPages.remove(pageIndex)
                    renderIfNeeded(pageIndex: pageIndex)
                }
                .controlSize(.small)
            }
            .frame(width: min(availableSize.width, 460), height: min(availableSize.height, 640))
            .background(Color.secondary.opacity(0.08))
        } else {
            ZStack {
                Rectangle().fill(Color.secondary.opacity(0.08))
                ProgressView()
            }
            .frame(width: min(availableSize.width, 460), height: min(availableSize.height, 640))
            .onAppear { renderIfNeeded(pageIndex: pageIndex) }
        }
    }

    private func loupeTarget(at point: CGPoint) -> LoupeTargetInfo? {
        for (pageIndex, frame) in pageFrames where frame.contains(point) {
            if let img = (session.cropWhiteMargins ? croppedPages[pageIndex] : nil) ?? renderedPages[pageIndex]?.image {
                return LoupeTargetInfo(image: img, frame: frame)
            }
        }
        return nil
    }

    private func toggleDoubleClickZoom() {
        CanvasSupport.toggleDoubleClickZoom(for: session)
    }

    private func currentEffectiveZoomScale(viewportSize: CGSize) -> Double {
        if let explicit = session.zoomMode.numericFactor {
            return explicit
        }
        guard let entry = renderedPages[session.currentPageIndex], entry.pointSize.width > 0 else {
            return 1.0
        }
        let spreadCount = (!session.layout.isContinuousScroll && (session.currentSpread?.logicalIndices.count == 2)) ? 2.0 : 1.0
        let width = spreadCount == 2 ? (viewportSize.width - 32) / 2 : viewportSize.width - 20
        let available = CGSize(width: max(120, width), height: max(120, viewportSize.height - 20))
        let pt = croppedPointSize(entry: entry, pageIndex: session.currentPageIndex)
        let target = computeTargetSize(pointSize: pt, availableSize: available)
        return max(0.25, target.width / max(1, pt.width))
    }

    private func croppedPointSize(entry: RenderedPDFPage, pageIndex: Int) -> CGSize {
        guard session.cropWhiteMargins, let norm = activeCropRect(for: pageIndex) else {
            return entry.pointSize
        }
        return CGSize(
            width: max(1, entry.pointSize.width * norm.width),
            height: max(1, entry.pointSize.height * norm.height)
        )
    }

    private func searchHighlight(rects: [CGRect], pageSize: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(rects.indices, id: \.self) { index in
                let rect = rects[index]
                Rectangle()
                    .fill(.yellow.opacity(0.38))
                    .frame(width: rect.width * pageSize.width, height: rect.height * pageSize.height)
                    .offset(x: rect.minX * pageSize.width, y: rect.minY * pageSize.height)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func computeTargetSize(pointSize: CGSize, availableSize: CGSize) -> CGSize {
        guard pointSize.width > 0, pointSize.height > 0 else { return availableSize }
        if session.layout == .webtoon {
            let ratio = availableSize.width / pointSize.width
            return CGSize(width: availableSize.width, height: pointSize.height * ratio)
        }
        switch session.zoomMode {
        case .fitPage:
            let ratio = min(availableSize.width / pointSize.width, availableSize.height / pointSize.height)
            return CGSize(width: pointSize.width * ratio, height: pointSize.height * ratio)
        case .fitWidth:
            let ratio = availableSize.width / pointSize.width
            return CGSize(width: availableSize.width, height: pointSize.height * ratio)
        case .fitHeight:
            let ratio = availableSize.height / pointSize.height
            return CGSize(width: pointSize.width * ratio, height: availableSize.height)
        case .originalSize:
            return pointSize
        case .custom(let factor):
            return CGSize(width: pointSize.width * factor, height: pointSize.height * factor)
        }
    }

    private func desiredRenderDPI(pointSize: CGSize?) -> Int {
        let scale = max(1.0, displayScale)
        let available: CGSize
        if session.layout.isContinuousScroll {
            available = CGSize(width: max(120, viewportSize.width - 32), height: max(200, viewportSize.height))
        } else {
            let spreadCount = (session.currentSpread?.logicalIndices.count == 2) ? 2.0 : 1.0
            let w = spreadCount == 2 ? (viewportSize.width - 32) / 2 : viewportSize.width - 20
            available = CGSize(width: max(120, w), height: max(120, viewportSize.height - 20))
        }

        let effectiveZoom: Double
        if let pointSize, pointSize.width > 0, pointSize.height > 0 {
            let target = computeTargetSize(pointSize: pointSize, availableSize: available)
            effectiveZoom = max(0.5, target.width / pointSize.width)
        } else {
            switch session.zoomMode {
            case .custom(let factor): effectiveZoom = max(1.0, factor)
            case .fitWidth: effectiveZoom = 1.5
            case .fitPage, .fitHeight, .originalSize: effectiveZoom = 1.0
            }
        }

        let rawDPI = 72.0 * scale * effectiveZoom
        let quantized = Int((rawDPI / 72.0).rounded(.up)) * 72
        return min(432, max(72, quantized))
    }

    private func activeCropRect(for pageIndex: Int) -> CGRect? {
        if session.uniformMarginCrop {
            return session.computedUniformCropRect ?? cropRects[pageIndex]
        }
        return cropRects[pageIndex]
    }

    private func buildCroppedImage(from nsImage: NSImage, normRect: CGRect) -> NSImage? {
        CanvasSupport.buildCroppedImage(from: nsImage, normRect: normRect)
    }

    private func rebuildCroppedCacheForLoaded() {
        for (idx, entry) in renderedPages {
            if let rect = activeCropRect(for: idx),
               let cropped = buildCroppedImage(from: entry.image, normRect: rect) {
                croppedPages[idx] = cropped
            }
        }
    }

    private func computeMissingCropRectsForLoaded() {
        let missing: [(Int, CGImage)] = renderedPages.compactMap { idx, entry in
            guard cropRects[idx] == nil || croppedPages[idx] == nil,
                  let cg = entry.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return (idx, cg)
        }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            let computed = missing.map { ($0.0, ImageDecoder.detectWhiteMarginCropRect(for: $0.1)) }
            await MainActor.run {
                let keep = keepRange(around: session.currentPageIndex)
                for (idx, rect) in computed where keep.contains(idx) {
                    cropRects[idx] = rect
                    if let entry = renderedPages[idx],
                       let cropped = buildCroppedImage(from: entry.image, normRect: activeCropRect(for: idx) ?? rect) {
                        croppedPages[idx] = cropped
                    }
                }
            }
        }
    }

    private func keepRange(around center: Int) -> Set<Int> {
        guard session.totalPages > 0 else { return [] }
        let lo = max(0, center - 3)
        let hi = min(session.totalPages - 1, center + 3)
        var keep = Set(lo...hi)
        keep.formUnion(visiblePageIndices)
        return keep
    }

    private func pruneCache(around center: Int) {
        let keep = keepRange(around: center)
        for key in Array(renderedPages.keys) where !keep.contains(key) {
            renderedPages.removeValue(forKey: key)
        }
        for key in Array(croppedPages.keys) where !keep.contains(key) {
            croppedPages.removeValue(forKey: key)
        }
        for key in Array(cropRects.keys) where !keep.contains(key) {
            cropRects.removeValue(forKey: key)
        }
        for key in Array(renderTasks.keys) where !keep.contains(key) {
            renderTasks.removeValue(forKey: key)?.cancel()
            inFlightDPI.removeValue(forKey: key)
        }
    }

    private func refreshForTargetDPI() {
        let activeIndices: Set<Int>
        if session.layout.isContinuousScroll {
            activeIndices = visiblePageIndices.isEmpty ? [session.currentPageIndex] : visiblePageIndices
        } else {
            activeIndices = Set(session.currentSpread?.logicalIndices ?? [session.currentPageIndex])
        }
        for idx in activeIndices {
            renderIfNeeded(pageIndex: idx)
        }
    }

    private func preloadVisible() {
        let indices = session.currentSpread?.logicalIndices ?? [session.currentPageIndex]
        for idx in indices {
            renderIfNeeded(pageIndex: idx)
        }
        if session.cropWhiteMargins && !session.uniformMarginCrop {
            computeMissingCropRectsForLoaded()
        }
        pruneCache(around: session.currentPageIndex)
    }

    private func renderIfNeeded(pageIndex: Int) {
        guard case .pdf(let pdfEngine) = session.engine else { return }
        guard !failedPages.contains(pageIndex) else { return }
        let knownPointSize = renderedPages[pageIndex]?.pointSize
        let targetDPI = desiredRenderDPI(pointSize: knownPointSize)
        if let existing = renderedPages[pageIndex], existing.renderedDPI >= targetDPI {
            if session.cropWhiteMargins && croppedPages[pageIndex] == nil,
               let rect = activeCropRect(for: pageIndex) {
                croppedPages[pageIndex] = buildCroppedImage(from: existing.image, normRect: rect)
            }
            return
        }
        if let pendingDPI = inFlightDPI[pageIndex], pendingDPI >= targetDPI {
            return
        }
        if session.preferredPDFRenderDPI != Double(targetDPI) {
            session.preferredPDFRenderDPI = Double(targetDPI)
        }
        renderTasks[pageIndex]?.cancel()
        inFlightDPI[pageIndex] = targetDPI

        renderTasks[pageIndex] = Task {
            defer {
                if inFlightDPI[pageIndex] == targetDPI {
                    inFlightDPI.removeValue(forKey: pageIndex)
                    renderTasks.removeValue(forKey: pageIndex)
                }
            }
            do {
                let pointSize = try await pdfEngine.pageSizePoints(at: pageIndex)
                try Task.checkCancellation()
                let adjustedDPI = desiredRenderDPI(pointSize: pointSize)
                let cg = try await pdfEngine.renderPage(at: pageIndex, dpi: Double(adjustedDPI))
                try Task.checkCancellation()
                let detectedCrop: CGRect? = (session.cropWhiteMargins && !session.uniformMarginCrop && cropRects[pageIndex] == nil)
                    ? await Task.detached(priority: .userInitiated) {
                        ImageDecoder.detectWhiteMarginCropRect(for: cg)
                    }.value
                    : nil
                try Task.checkCancellation()

                let keep = keepRange(around: session.currentPageIndex)
                guard keep.contains(pageIndex) else { return }
                if let current = renderedPages[pageIndex], current.renderedDPI > adjustedDPI {
                    return
                }
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: pointSize.width, height: pointSize.height))
                renderedPages[pageIndex] = RenderedPDFPage(
                    image: nsImg,
                    pointSize: pointSize,
                    renderedDPI: adjustedDPI
                )
                if let detectedCrop {
                    cropRects[pageIndex] = detectedCrop
                }
                if session.cropWhiteMargins, let rect = activeCropRect(for: pageIndex) {
                    croppedPages[pageIndex] = buildCroppedImage(from: nsImg, normRect: rect)
                }
                pruneCache(around: session.currentPageIndex)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                failedPages.insert(pageIndex)
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func copyPage(pageIndex: Int) {
        Task {
            if let cg = try? await session.renderExportImage(forPage: pageIndex, pdfDPI: 300) {
                CanvasSupport.copyCGImageToClipboard(cg)
            }
        }
    }
}
