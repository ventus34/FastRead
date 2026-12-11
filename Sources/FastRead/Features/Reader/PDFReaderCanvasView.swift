@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct PDFReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let onExportPage: (Int) -> Void
    let onExportCurrentSpread: () -> Void

    @State private var renderedPages: [Int: NSImage] = [:]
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
                    let indices = spread.visualIndices(direction: session.direction)
                    ScrollView([.horizontal, .vertical]) {
                        HStack(spacing: 8) {
                            ForEach(indices, id: \.self) { idx in
                                pdfPageView(
                                    pageIndex: idx,
                                    availableSize: CGSize(
                                        width: indices.count == 2 ? max(120, (geo.size.width - 32) / 2) : max(120, geo.size.width - 20),
                                        height: max(120, geo.size.height - 20)
                                    )
                                )
                            }
                        }
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                }
            }
        }
        .onChange(of: session.currentSpreadIndex) { _, _ in
            if session.layout != .continuous {
                preloadVisible()
            }
        }
        .task {
            preloadVisible()
        }
    }

    private func continuousScrollView(viewportSize: CGSize) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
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
                .padding(.vertical, 12)
            }
            .onAppear {
                scrollContinuous(proxy: proxy, to: session.currentPageIndex)
            }
            .onChange(of: session.navigationRequestID) { _, _ in
                scrollContinuous(proxy: proxy, to: session.currentPageIndex)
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
        proxy.scrollTo(pageIndex, anchor: .top)
        programmaticScrollResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            isProgrammaticScrolling = false
        }
    }

    @ViewBuilder
    private func pdfPageView(pageIndex: Int, availableSize: CGSize) -> some View {
        if let nsImage = renderedPages[pageIndex] {
            let size = computeTargetSize(imageSize: nsImage.size, availableSize: availableSize)
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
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

    private func computeTargetSize(imageSize: CGSize, availableSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return availableSize }
        switch session.zoomMode {
        case .fitPage:
            let ratio = min(availableSize.width / imageSize.width, availableSize.height / imageSize.height)
            return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
        case .fitWidth:
            let ratio = availableSize.width / imageSize.width
            return CGSize(width: availableSize.width, height: imageSize.height * ratio)
        case .fitHeight:
            let ratio = availableSize.height / imageSize.height
            return CGSize(width: imageSize.width * ratio, height: availableSize.height)
        case .originalSize:
            return CGSize(width: imageSize.width / 2.0, height: imageSize.height / 2.0)
        case .custom(let factor):
            return CGSize(width: (imageSize.width / 2.0) * factor, height: (imageSize.height / 2.0) * factor)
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
        if renderedPages.count > keep.count {
            renderedPages = renderedPages.filter { keep.contains($0.key) }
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
        guard renderedPages[pageIndex] == nil, case .pdf(let pdfEngine) = session.engine else { return }
        Task {
            do {
                let cg = try await pdfEngine.renderPage(at: pageIndex, dpi: 144.0)
                let keep = keepRange(around: session.currentPageIndex)
                guard keep.contains(pageIndex) else { return }
                renderedPages[pageIndex] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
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
