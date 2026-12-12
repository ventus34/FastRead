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
    let onExportPage: (Int) -> Void
    let onExportCurrentSpread: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var renderedPages: [Int: RenderedPDFPage] = [:]
    @State private var inFlightDPI: [Int: Int] = [:]
    @State private var visiblePageIndices: Set<Int> = []
    @State private var isProgrammaticScrolling = false
    @State private var programmaticScrollResetTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(nsColor: .windowBackgroundColor)

                if session.layout == .continuous {
                    continuousScrollView(viewportSize: geo.size)
                } else if let spread = session.currentSpread {
                    pagedSpreadView(spread, viewportSize: geo.size)
                }
            }
        }
        .onChange(of: session.currentSpreadIndex) { _, _ in
            if session.layout != .continuous {
                preloadVisible()
            }
        }
        .onChange(of: session.spreads) { _, _ in
            if session.layout != .continuous {
                preloadVisible()
            }
        }
        .onChange(of: session.zoomMode) { _, _ in
            refreshForTargetDPI()
        }
        .onChange(of: displayScale) { _, _ in
            refreshForTargetDPI()
        }
        .task {
            preloadVisible()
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
                        pdfPageView(pageIndex: idx, availableSize: availableSize)
                            .id(idx)
                    }
                }
                .frame(minWidth: viewportSize.width, minHeight: viewportSize.height)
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
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: 14) {
                    ForEach(0..<session.totalPages, id: \.self) { idx in
                        pdfPageView(
                            pageIndex: idx,
                            availableSize: CGSize(width: max(120, viewportSize.width - 32), height: max(200, viewportSize.height))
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
                            pruneCache(around: session.currentPageIndex)
                            if !isProgrammaticScrolling, let topVisible = visiblePageIndices.min() {
                                session.updateVisiblePageFromScroll(topVisible)
                            }
                        }
                    }
                }
                .frame(minWidth: viewportSize.width)
                .padding(.vertical, 12)
                .background {
                    ContinuousScrollKeyboardTarget(session: session)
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
    private func pdfPageView(pageIndex: Int, availableSize: CGSize) -> some View {
        if let entry = renderedPages[pageIndex] {
            let size = computeTargetSize(pointSize: entry.pointSize, availableSize: availableSize)
            Image(nsImage: entry.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
                .overlay {
                    if let result = session.presentedSearchResult, result.locator.pageIndex == pageIndex {
                        searchHighlight(rects: result.pdfHighlightRects, pageSize: size)
                    }
                }
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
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
                        session.jumpToPage(pageIndex)
                        session.toggleBookmark()
                    }
                }
        } else {
            ZStack {
                Rectangle().fill(Color.secondary.opacity(0.08))
                ProgressView()
            }
            .frame(width: min(availableSize.width, 460), height: min(availableSize.height, 640))
            .onAppear { renderIfNeeded(pageIndex: pageIndex) }
        }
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

    private func desiredRenderDPI() -> Int {
        let scale = max(1.0, displayScale)
        let zoomMultiplier: Double
        switch session.zoomMode {
        case .custom(let factor):
            zoomMultiplier = max(1.0, factor)
        case .fitWidth:
            zoomMultiplier = 1.5
        case .fitPage, .fitHeight, .originalSize:
            zoomMultiplier = 1.0
        }
        let rawDPI = 72.0 * scale * zoomMultiplier
        let quantized = Int((rawDPI / 72.0).rounded(.up)) * 72
        return min(432, max(72, quantized))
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
    }

    private func refreshForTargetDPI() {
        let activeIndices: Set<Int>
        if session.layout == .continuous {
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
        pruneCache(around: session.currentPageIndex)
    }

    private func renderIfNeeded(pageIndex: Int) {
        guard case .pdf(let pdfEngine) = session.engine else { return }
        let targetDPI = desiredRenderDPI()
        if let existing = renderedPages[pageIndex], existing.renderedDPI >= targetDPI {
            return
        }
        if let pendingDPI = inFlightDPI[pageIndex], pendingDPI >= targetDPI {
            return
        }
        inFlightDPI[pageIndex] = targetDPI

        Task {
            defer {
                if inFlightDPI[pageIndex] == targetDPI {
                    inFlightDPI.removeValue(forKey: pageIndex)
                }
            }
            do {
                let pointSize = try await pdfEngine.pageSizePoints(at: pageIndex)
                let cg = try await pdfEngine.renderPage(at: pageIndex, dpi: Double(targetDPI))
                let keep = keepRange(around: session.currentPageIndex)
                guard keep.contains(pageIndex) else { return }
                if let current = renderedPages[pageIndex], current.renderedDPI > targetDPI {
                    return
                }
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: pointSize.width, height: pointSize.height))
                renderedPages[pageIndex] = RenderedPDFPage(
                    image: nsImg,
                    pointSize: pointSize,
                    renderedDPI: targetDPI
                )
                pruneCache(around: session.currentPageIndex)
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func copyPage(pageIndex: Int) {
        Task {
            if let cg = try? await session.renderExportImage(forPage: pageIndex, pdfDPI: 300) {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
            }
        }
    }
}
