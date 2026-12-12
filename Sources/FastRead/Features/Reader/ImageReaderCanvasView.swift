@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ImageReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let isLoupeActive: Bool
    let onExportPage: (Int, ExportOperation) -> Void
    let onExportCurrentSpread: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImages: [Int: NSImage] = [:]
    @State private var croppedImages: [Int: NSImage] = [:]
    @State private var cropRects: [Int: CGRect] = [:]
    @State private var inFlightPages: Set<Int> = []
    @State private var failedPages: Set<Int> = []
    @State private var liveMagnification: CGFloat = 1.0
    @State private var visiblePageIndices: Set<Int> = []
    @State private var isProgrammaticScrolling = false
    @State private var programmaticScrollResetTask: Task<Void, Never>?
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
                    pagedSpreadView(spread: spread, viewportSize: geo.size)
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
            .coordinateSpace(name: "ImageCanvasSpace")
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverPoint = loc
                case .ended:
                    hoverPoint = nil
                }
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        liveMagnification = max(0.25, min(4.0, value))
                    }
                    .onEnded { value in
                        let currentEffective = currentEffectiveZoomScale(viewportSize: geo.size)
                        let next = max(0.25, min(5.0, currentEffective * value))
                        session.zoomMode = .custom(next)
                        liveMagnification = 1.0
                    }
            )
        }
        .onChange(of: session.currentSpreadIndex) { _, _ in
            if !session.layout.isContinuousScroll {
                pageFrames.removeAll()
                preloadVisiblePages()
            }
        }
        .onChange(of: session.spreads) { _, _ in
            if !session.layout.isContinuousScroll {
                pageFrames.removeAll()
                preloadVisiblePages()
            }
        }
        .onChange(of: session.layout) { _, _ in
            pageFrames.removeAll()
            preloadVisiblePages()
        }
        .onChange(of: session.cropWhiteMargins) { _, enabled in
            croppedImages.removeAll()
            if enabled {
                if session.uniformMarginCrop {
                    session.ensureUniformCropComputed()
                } else {
                    computeMissingCropRectsForLoadedPages()
                }
            }
            preloadVisiblePages()
        }
        .onChange(of: session.uniformMarginCrop) { _, _ in
            croppedImages.removeAll()
            if session.cropWhiteMargins {
                if session.uniformMarginCrop {
                    session.ensureUniformCropComputed()
                } else {
                    computeMissingCropRectsForLoadedPages()
                }
            }
        }
        .onChange(of: session.computedUniformCropRect) { _, _ in
            if session.cropWhiteMargins && session.uniformMarginCrop {
                croppedImages.removeAll()
                rebuildCroppedCacheForLoaded()
            }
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
                        explicitScale: zoomFactor,
                        livePinchScale: zoomFactor == nil ? liveMagnification : 1.0
                    )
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
    }

    private func continuousScrollView(viewportSize: CGSize) -> some View {
        let isWebtoon = session.layout == .webtoon
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: isWebtoon ? 0 : 12) {
                    ForEach(0..<session.totalPages, id: \.self) { pageIdx in
                        singlePageImageView(
                            pageIndex: pageIdx,
                            availableSize: CGSize(
                                width: isWebtoon ? max(120, viewportSize.width) : max(120, viewportSize.width - 32),
                                height: max(200, viewportSize.height)
                            ),
                            explicitScale: isWebtoon ? nil : session.zoomMode.numericFactor,
                            livePinchScale: liveMagnification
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
                            pageFrames.removeValue(forKey: pageIdx)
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
        explicitScale: Double?,
        livePinchScale: CGFloat
    ) -> some View {
        if let baseImage = loadedImages[pageIndex] {
            let displayImage = (session.cropWhiteMargins ? croppedImages[pageIndex] : nil) ?? baseImage
            let imgSize = displayImage.size
            let rawSize = computeTargetSize(imageSize: imgSize, availableSize: availableSize, explicitScale: explicitScale)
            let targetSize = CGSize(width: rawSize.width * livePinchScale, height: rawSize.height * livePinchScale)

            Image(nsImage: displayImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: targetSize.width, height: targetSize.height)
                .applyImagePreviewFilter(session.imageFilter)
                .background(
                    GeometryReader { pageGeo in
                        Color.clear
                            .onAppear {
                                pageFrames[pageIndex] = pageGeo.frame(in: .named("ImageCanvasSpace"))
                            }
                            .onChange(of: pageGeo.frame(in: .named("ImageCanvasSpace"))) { _, newFrame in
                                pageFrames[pageIndex] = newFrame
                            }
                    }
                )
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
        } else if failedPages.contains(pageIndex) {
            VStack(spacing: 8) {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Unable to load page \(pageIndex + 1)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    failedPages.remove(pageIndex)
                    loadImageIfNeeded(for: pageIndex)
                }
                .controlSize(.small)
            }
            .frame(width: min(availableSize.width, 420), height: min(availableSize.height, 600))
            .background(Color.secondary.opacity(0.08))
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

    private func loupeTarget(at point: CGPoint) -> LoupeTargetInfo? {
        for (pageIndex, frame) in pageFrames where frame.contains(point) {
            if let img = (session.cropWhiteMargins ? croppedImages[pageIndex] : nil) ?? loadedImages[pageIndex] {
                return LoupeTargetInfo(image: img, frame: frame)
            }
        }
        return nil
    }

    private func toggleDoubleClickZoom() {
        if session.zoomMode == .originalSize {
            session.zoomMode = (session.layout == .webtoon) ? .fitWidth : .fitPage
        } else {
            session.zoomMode = .originalSize
        }
    }

    private func currentEffectiveZoomScale(viewportSize: CGSize) -> Double {
        if let explicit = session.zoomMode.numericFactor {
            return explicit
        }
        let idx = session.currentPageIndex
        guard let nsImage = (session.cropWhiteMargins ? croppedImages[idx] : nil) ?? loadedImages[idx],
              nsImage.size.width > 0, nsImage.size.height > 0 else {
            return 1.0
        }
        let backingScale = max(1.0, displayScale)
        let naturalPtW = nsImage.size.width / backingScale
        let spreadCount = (!session.layout.isContinuousScroll && (session.currentSpread?.logicalIndices.count == 2)) ? 2.0 : 1.0
        let available = CGSize(
            width: spreadCount == 2 ? max(100, (viewportSize.width - 24) / 2) : max(100, viewportSize.width - 16),
            height: max(100, viewportSize.height - 16)
        )
        let target = computeTargetSize(imageSize: nsImage.size, availableSize: available, explicitScale: nil)
        return max(0.25, target.width / max(1, naturalPtW))
    }

    private func computeTargetSize(imageSize: CGSize, availableSize: CGSize, explicitScale: Double?) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return availableSize }
        let backingScale = max(1.0, displayScale)
        let pixelAccuratePointSize = CGSize(
            width: imageSize.width / backingScale,
            height: imageSize.height / backingScale
        )
        if let explicitScale {
            return CGSize(
                width: pixelAccuratePointSize.width * explicitScale,
                height: pixelAccuratePointSize.height * explicitScale
            )
        }
        if session.layout == .webtoon {
            let ratio = availableSize.width / imageSize.width
            return CGSize(width: availableSize.width, height: imageSize.height * ratio)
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
            return pixelAccuratePointSize
        case .custom(let factor):
            return CGSize(
                width: pixelAccuratePointSize.width * factor,
                height: pixelAccuratePointSize.height * factor
            )
        }
    }

    private func buildCroppedImage(from nsImage: NSImage, normRect: CGRect) -> NSImage? {
        guard let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let pxRect = CGRect(
            x: normRect.origin.x * Double(cg.width),
            y: normRect.origin.y * Double(cg.height),
            width: normRect.size.width * Double(cg.width),
            height: normRect.size.height * Double(cg.height)
        ).integral
        guard !pxRect.isEmpty, let cropped = cg.cropping(to: pxRect) else { return nil }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }

    private func rebuildCroppedCacheForLoaded() {
        for (idx, img) in loadedImages {
            if let rect = activeCropRect(for: idx),
               let cropped = buildCroppedImage(from: img, normRect: rect) {
                croppedImages[idx] = cropped
            }
        }
    }

    private func activeCropRect(for pageIndex: Int) -> CGRect? {
        if session.uniformMarginCrop {
            return session.computedUniformCropRect ?? cropRects[pageIndex]
        }
        return cropRects[pageIndex]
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
        for key in Array(loadedImages.keys) where !keep.contains(key) {
            loadedImages.removeValue(forKey: key)
        }
        for key in Array(croppedImages.keys) where !keep.contains(key) {
            croppedImages.removeValue(forKey: key)
        }
        for key in Array(cropRects.keys) where !keep.contains(key) {
            cropRects.removeValue(forKey: key)
        }
    }

    private func computeMissingCropRectsForLoadedPages() {
        let missing: [(Int, NSImage)] = loadedImages.compactMap { idx, nsImg in
            (cropRects[idx] == nil || croppedImages[idx] == nil) ? (idx, nsImg) : nil
        }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            var computed: [(Int, CGRect)] = []
            for (idx, nsImg) in missing {
                if let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    computed.append((idx, ImageDecoder.detectWhiteMarginCropRect(for: cg)))
                }
            }
            await MainActor.run {
                let keep = keepRange(around: session.currentPageIndex)
                for (idx, rect) in computed where keep.contains(idx) {
                    cropRects[idx] = rect
                    if let nsImg = loadedImages[idx],
                       let cropped = buildCroppedImage(from: nsImg, normRect: activeCropRect(for: idx) ?? rect) {
                        croppedImages[idx] = cropped
                    }
                }
            }
        }
    }

    private func preloadVisiblePages() {
        let indices = session.currentSpread?.logicalIndices ?? [session.currentPageIndex]
        for idx in indices {
            loadImageIfNeeded(for: idx)
        }
        if session.cropWhiteMargins && !session.uniformMarginCrop {
            computeMissingCropRectsForLoadedPages()
        }
        pruneCache(around: session.currentPageIndex)
    }

    private func loadImageIfNeeded(for pageIndex: Int) {
        if let existing = loadedImages[pageIndex] {
            if session.cropWhiteMargins && croppedImages[pageIndex] == nil {
                if let rect = activeCropRect(for: pageIndex) {
                    croppedImages[pageIndex] = buildCroppedImage(from: existing, normRect: rect)
                } else if !session.uniformMarginCrop,
                          let cg = existing.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    Task.detached(priority: .userInitiated) {
                        let rect = ImageDecoder.detectWhiteMarginCropRect(for: cg)
                        await MainActor.run {
                            cropRects[pageIndex] = rect
                            if let img = loadedImages[pageIndex] {
                                croppedImages[pageIndex] = buildCroppedImage(from: img, normRect: rect)
                            }
                        }
                    }
                }
            }
            return
        }
        guard !inFlightPages.contains(pageIndex), !failedPages.contains(pageIndex) else { return }
        inFlightPages.insert(pageIndex)

        Task {
            defer { inFlightPages.remove(pageIndex) }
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
                let shouldDetectCrop = session.cropWhiteMargins && !session.uniformMarginCrop && cropRects[pageIndex] == nil
                let detectedCrop: CGRect? = shouldDetectCrop
                    ? await Task.detached(priority: .userInitiated) {
                        ImageDecoder.detectWhiteMarginCropRect(for: cgImage)
                    }.value
                    : nil

                let keep = keepRange(around: session.currentPageIndex)
                guard keep.contains(pageIndex) else { return }
                let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                loadedImages[pageIndex] = nsImg
                if let detectedCrop {
                    cropRects[pageIndex] = detectedCrop
                }
                if session.cropWhiteMargins, let rect = activeCropRect(for: pageIndex) {
                    croppedImages[pageIndex] = buildCroppedImage(from: nsImg, normRect: rect)
                }
                pruneCache(around: session.currentPageIndex)
            } catch {
                failedPages.insert(pageIndex)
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
