@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ImageReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let onExportPage: (Int, ExportOperation) -> Void
    let onExportCurrentSpread: () -> Void

    @State private var loadedImages: [Int: NSImage] = [:]
    @State private var cropRects: [Int: CGRect] = [:]
    @State private var panOffset: CGSize = .zero
    @State private var liveMagnification: CGFloat = 1.0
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
                    pagedSpreadView(spread: spread, viewportSize: geo.size)
                }
            }
        }
        .gesture(
            MagnificationGesture()
                .onChanged { value in
                    liveMagnification = value
                }
                .onEnded { value in
                    let base = session.zoomMode.numericFactor ?? 1.0
                    let next = max(0.25, min(5.0, base * value))
                    session.zoomMode = .custom(next)
                    liveMagnification = 1.0
                }
        )
        .onChange(of: session.currentSpreadIndex) { _, _ in
            if session.layout != .continuous {
                panOffset = .zero
                preloadVisiblePages()
            }
        }
        .onChange(of: session.cropWhiteMargins) { _, _ in
            preloadVisiblePages()
        }
        .task {
            preloadVisiblePages()
        }
    }

    private func pagedSpreadView(spread: PageSpread, viewportSize: CGSize) -> some View {
        let indices = spread.visualIndices(direction: session.direction)
        let zoomFactor = session.zoomMode.numericFactor.map { $0 * liveMagnification }

        return ScrollView([.horizontal, .vertical]) {
            HStack(spacing: 4) {
                ForEach(indices, id: \.self) { pageIdx in
                    singlePageImageView(
                        pageIndex: pageIdx,
                        availableSize: CGSize(
                            width: indices.count == 2 ? max(100, (viewportSize.width - 24) / 2) : max(100, viewportSize.width - 16),
                            height: max(100, viewportSize.height - 16)
                        ),
                        explicitScale: zoomFactor
                    )
                }
            }
            .frame(minWidth: viewportSize.width, minHeight: viewportSize.height)
            .offset(panOffset)
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    if session.zoomMode.numericFactor != nil {
                        panOffset = value.translation
                    }
                }
                .onEnded { _ in
                    if session.zoomMode.numericFactor == nil {
                        panOffset = .zero
                    }
                }
        )
    }

    private func continuousScrollView(viewportSize: CGSize) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(0..<session.totalPages, id: \.self) { pageIdx in
                        singlePageImageView(
                            pageIndex: pageIdx,
                            availableSize: CGSize(width: max(120, viewportSize.width - 32), height: max(200, viewportSize.height)),
                            explicitScale: session.zoomMode.numericFactor
                        )
                        .id(pageIdx)
                        .onAppear {
                            visiblePageIndices.insert(pageIdx)
                            loadImageIfNeeded(for: pageIdx)
                            pruneCache(around: pageIdx)
                            if !isProgrammaticScrolling, let topVisible = visiblePageIndices.min() {
                                session.updateVisiblePageFromScroll(topVisible)
                            }
                        }
                        .onDisappear {
                            visiblePageIndices.remove(pageIdx)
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
        loadImageIfNeeded(for: pageIndex)
        pruneCache(around: pageIndex)
        proxy.scrollTo(pageIndex, anchor: .top)
        programmaticScrollResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            isProgrammaticScrolling = false
        }
    }

    @ViewBuilder
    private func singlePageImageView(
        pageIndex: Int,
        availableSize: CGSize,
        explicitScale: Double?
    ) -> some View {
        if let nsImage = loadedImages[pageIndex] {
            let displayImage = croppedPreviewImageIfNeeded(nsImage, pageIndex: pageIndex)
            let imgSize = displayImage.size
            let targetSize = computeTargetSize(imageSize: imgSize, availableSize: availableSize, explicitScale: explicitScale)

            Image(nsImage: displayImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: targetSize.width, height: targetSize.height)
                .contextMenu {
                    if session.canExportOriginal(forPage: pageIndex) {
                        Button("Export Original Image…") {
                            onExportPage(pageIndex, .original)
                        }
                    }
                    Button("Export Rendered Page…") {
                        onExportPage(pageIndex, .renderedPage)
                    }
                    Button("Export Spread…") {
                        onExportCurrentSpread()
                    }
                    Divider()
                    Button("Copy Image to Clipboard") {
                        copyPageToClipboard(pageIndex: pageIndex)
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
                Rectangle()
                    .fill(Color.secondary.opacity(0.08))
                ProgressView()
            }
            .frame(width: min(availableSize.width, 420), height: min(availableSize.height, 600))
            .onAppear {
                loadImageIfNeeded(for: pageIndex)
            }
        }
    }

    private func computeTargetSize(imageSize: CGSize, availableSize: CGSize, explicitScale: Double?) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return availableSize }
        if let explicitScale {
            return CGSize(width: imageSize.width * explicitScale, height: imageSize.height * explicitScale)
        }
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
            return imageSize
        case .custom(let factor):
            return CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
        }
    }

    private func croppedPreviewImageIfNeeded(_ nsImage: NSImage, pageIndex: Int) -> NSImage {
        guard session.cropWhiteMargins,
              let normRect = cropRects[pageIndex],
              let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nsImage
        }
        let pxRect = CGRect(
            x: normRect.origin.x * Double(cg.width),
            y: normRect.origin.y * Double(cg.height),
            width: normRect.size.width * Double(cg.width),
            height: normRect.size.height * Double(cg.height)
        ).integral
        if let cropped = cg.cropping(to: pxRect) {
            return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
        }
        return nsImage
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
        if loadedImages.count > keep.count {
            loadedImages = loadedImages.filter { keep.contains($0.key) }
        }
        if cropRects.count > keep.count {
            cropRects = cropRects.filter { keep.contains($0.key) }
        }
    }

    private func preloadVisiblePages() {
        let indices = session.currentSpread?.logicalIndices ?? [session.currentPageIndex]
        for idx in indices {
            loadImageIfNeeded(for: idx)
        }
        pruneCache(around: session.currentPageIndex)
    }

    private func loadImageIfNeeded(for pageIndex: Int) {
        guard loadedImages[pageIndex] == nil else { return }
        Task {
            do {
                let cgImage: CGImage?
                switch session.engine {
                case .image(let imgEngine):
                    cgImage = try await imgEngine.decodedImage(at: pageIndex)
                case .epub(let epubEngine):
                    cgImage = try await epubEngine.decodedFixedImage(atSpineIndex: pageIndex)
                case .pdf:
                    cgImage = nil
                }
                guard let cgImage else { return }
                let keep = keepRange(around: session.currentPageIndex)
                guard keep.contains(pageIndex) else { return }
                let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                loadedImages[pageIndex] = nsImg
                if session.cropWhiteMargins && cropRects[pageIndex] == nil {
                    cropRects[pageIndex] = ImageDecoder.detectWhiteMarginCropRect(for: cgImage)
                }
                pruneCache(around: session.currentPageIndex)
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func copyPageToClipboard(pageIndex: Int) {
        Task {
            if let cg = try? await session.renderExportImage(forPage: pageIndex) {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
            }
        }
    }
}
