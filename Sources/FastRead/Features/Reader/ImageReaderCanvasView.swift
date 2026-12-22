@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ImageReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let isLoupeActive: Bool
    let onExportPage: (Int, ExportOperation) -> Void
    let onExportCurrentSpread: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var presentedSpread: PageSpread?
    @State private var loadedImages: [Int: NSImage] = [:]
    @State private var loadedImageCosts: [Int: Int] = [:]
    @State private var croppedImages: [Int: NSImage] = [:]
    @State private var cropRects: [Int: CGRect] = [:]
    private struct PageLoadEntry {
        let id: UUID
        let task: Task<(any Error)?, Never>
    }

    @State private var pageLoadTasks: [Int: PageLoadEntry] = [:]
    @State private var cropTask: Task<Void, Never>?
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
                } else if let presentedSpread {
                    pagedSpreadView(spread: presentedSpread, viewportSize: geo.size)
                        .transaction { $0.animation = nil }
                } else {
                    ProgressView()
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
        .task(id: pageRequest) {
            if let request = pageRequest {
                await prepareSpread(request)
            } else {
                presentedSpread = nil
                pageFrames.removeAll()
                loadImageIfNeeded(for: session.currentPageIndex)
                pruneCache(around: session.currentPageIndex)
                if session.cropWhiteMargins { rebuildCroppedCacheForLoaded() }
            }
        }
        .onChange(of: session.cropWhiteMargins) { _, _ in refreshCrops() }
        .onChange(of: session.uniformMarginCrop) { _, _ in refreshCrops() }
        .onChange(of: session.computedUniformCropRect) { _, _ in
            if session.cropWhiteMargins && session.uniformMarginCrop {
                croppedImages.removeAll()
                rebuildCroppedCacheForLoaded()
            }
        }
        .onDisappear {
            cropTask?.cancel()
            cropTask = nil
            programmaticScrollResetTask?.cancel()
            programmaticScrollResetTask = nil
            for entry in pageLoadTasks.values { entry.task.cancel() }
            pageLoadTasks.removeAll()
        }
    }

    private func pagedSpreadView(spread: PageSpread, viewportSize: CGSize) -> some View {
        let indices = spread.visualIndices(direction: session.direction)
        let zoomFactor = session.zoomMode.numericFactor.map { $0 * liveMagnification }

        let joinedHeight = joinedPageHeight(spread, viewportSize: viewportSize, scale: zoomFactor)
        return ScrollView([.horizontal, .vertical]) {
            HStack(spacing: joinedHeight == nil ? 4 : 0) {
                ForEach(indices, id: \.self) { pageIdx in
                    singlePageImageView(
                        pageIndex: pageIdx,
                        availableSize: CGSize(
                            width: indices.count == 2 ? max(100, (viewportSize.width - 24) / 2) : max(100, viewportSize.width - 16),
                            height: max(100, viewportSize.height - 16)
                        ),
                        explicitScale: zoomFactor,
                        livePinchScale: zoomFactor == nil ? liveMagnification : 1.0,
                        joinedHeight: joinedHeight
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
        livePinchScale: CGFloat,
        joinedHeight: CGFloat? = nil
    ) -> some View {
        if let displayImage = displayImage(at: pageIndex) {
            let imgSize = displayImage.size
            let rawSize = joinedHeight.map { CGSize(width: $0 * imgSize.width / imgSize.height, height: $0) }
                ?? computeTargetSize(imageSize: imgSize, availableSize: availableSize, explicitScale: explicitScale)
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
                                if isLoupeActive || !session.layout.isContinuousScroll {
                                    pageFrames[pageIndex] = pageGeo.frame(in: .named("ImageCanvasSpace"))
                                }
                            }
                            .onChange(of: pageGeo.frame(in: .named("ImageCanvasSpace"))) { _, newFrame in
                                if isLoupeActive || !session.layout.isContinuousScroll {
                                    pageFrames[pageIndex] = newFrame
                                }
                            }
                            .onChange(of: isLoupeActive) { _, active in
                                if active {
                                    pageFrames[pageIndex] = pageGeo.frame(in: .named("ImageCanvasSpace"))
                                }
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
                        session.toggleBookmark(forPage: pageIndex)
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
        }
    }

    private func loupeTarget(at point: CGPoint) -> LoupeTargetInfo? {
        for (pageIndex, frame) in pageFrames where frame.contains(point) {
            if let img = displayImage(at: pageIndex) {
                return LoupeTargetInfo(image: img, frame: frame)
            }
        }
        return nil
    }

    private func toggleDoubleClickZoom() {
        CanvasSupport.toggleDoubleClickZoom(for: session)
    }

    // Size both halves as one illustration, even with slightly different scan sizes.
    private func joinedPageHeight(_ spread: PageSpread, viewportSize: CGSize, scale: Double?) -> CGFloat? {
        guard session.isJoinedSpread(spread), case .pair(let a, let b) = spread,
              let first = displayImage(at: a), let second = displayImage(at: b),
              first.size.height > 0, second.size.height > 0 else { return nil }
        let height = max(first.size.height, second.size.height)
        let width = height * (first.size.width / first.size.height + second.size.width / second.size.height)
        return computeTargetSize(
            imageSize: CGSize(width: width, height: height),
            availableSize: CGSize(width: max(100, viewportSize.width - 16), height: max(100, viewportSize.height - 16)),
            explicitScale: scale
        ).height
    }

    private func displayImage(at index: Int) -> NSImage? {
        (session.cropWhiteMargins ? croppedImages[index] : nil) ?? loadedImages[index]
    }

    private func currentEffectiveZoomScale(viewportSize: CGSize) -> Double {
        if let explicit = session.zoomMode.numericFactor {
            return explicit
        }
        if let spread = presentedSpread, let height = joinedPageHeight(spread, viewportSize: viewportSize, scale: nil) {
            let sourceHeight = spread.logicalIndices.compactMap { displayImage(at: $0)?.size.height }.max() ?? 1
            return height * max(1, displayScale) / sourceHeight
        }
        let idx = session.currentPageIndex
        guard let nsImage = displayImage(at: idx),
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
        CanvasSupport.computeTargetSize(
            contentSize: imageSize,
            availableSize: availableSize,
            layout: session.layout,
            zoomMode: session.zoomMode,
            backingScale: displayScale,
            explicitScale: explicitScale
        )
    }

    private func buildCroppedImage(from nsImage: NSImage, normRect: CGRect) -> NSImage? {
        CanvasSupport.buildCroppedImage(from: nsImage, normRect: normRect)
    }

    private func refreshCrops() {
        croppedImages.removeAll()
        guard session.cropWhiteMargins else { return }
        if session.uniformMarginCrop {
            session.ensureUniformCropComputed()
        } else {
            computeMissingCropRectsForLoadedPages()
        }
        rebuildCroppedCacheForLoaded()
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
        let uniform = session.uniformMarginCrop ? session.computedUniformCropRect : nil
        guard let spread = presentedSpread, spread.contains(pageIndex), session.isJoinedSpread(spread),
              case .pair(let a, let b) = spread,
              let first = uniform ?? cropRects[a], let second = uniform ?? cropRects[b] else {
            return uniform ?? cropRects[pageIndex]
        }
        // Keep both halves on the same baseline and never crop the inner edge.
        let vertical = first.union(second)
        let isLeft = spread.visualIndices(direction: session.direction).first == pageIndex
        let outer = pageIndex == a ? first : second
        return CGRect(x: isLeft ? outer.minX : 0, y: vertical.minY,
                      width: isLeft ? 1 - outer.minX : outer.maxX, height: vertical.height)
    }

    private func keepRange(around center: Int) -> Set<Int> {
        CanvasSupport.keepRange(
            around: center,
            totalPages: session.totalPages,
            visible: visiblePageIndices,
            pinned: presentedSpread?.logicalIndices ?? []
        )
    }

    private func pruneCache(around center: Int) {
        let keep = keepRange(around: center)
        for key in Array(loadedImages.keys) where !keep.contains(key) {
            loadedImages.removeValue(forKey: key)
            loadedImageCosts.removeValue(forKey: key)
        }
        for key in Array(croppedImages.keys) where !keep.contains(key) {
            croppedImages.removeValue(forKey: key)
        }
        for key in Array(cropRects.keys) where !keep.contains(key) {
            cropRects.removeValue(forKey: key)
        }
        for key in Array(pageLoadTasks.keys) where !keep.contains(key) {
            pageLoadTasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func computeMissingCropRectsForLoadedPages() {
        let missing: [(Int, CGImage)] = loadedImages.compactMap { idx, nsImg in
            guard cropRects[idx] == nil,
                  let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return (idx, cg)
        }
        guard !missing.isEmpty else { return }
        cropTask?.cancel()
        cropTask = Task { @MainActor in
            let computed = await Task.detached(priority: .userInitiated) {
                missing.map { ($0.0, ImageDecoder.detectWhiteMarginCropRect(for: $0.1)) }
            }.value
            guard !Task.isCancelled else { return }
            let keep = keepRange(around: session.currentPageIndex)
            for (idx, rect) in computed where keep.contains(idx) {
                cropRects[idx] = rect
            }
            if session.cropWhiteMargins { rebuildCroppedCacheForLoaded() }
        }
    }

    private struct PageRequest: Equatable {
        let spread: PageSpread
        let layout: ReadingLayout
        let direction: ReadingDirection
        let autoJoin: Bool
        let standaloneCover: Bool
        let pairingShift: Bool
    }

    private var pageRequest: PageRequest? {
        guard !session.layout.isContinuousScroll, let spread = session.currentSpread else { return nil }
        return PageRequest(spread: spread, layout: session.layout, direction: session.direction,
                           autoJoin: session.autoJoinSpreads, standaloneCover: session.coverIsStandalone,
                           pairingShift: session.pairingShift)
    }

    private func prepareSpread(_ request: PageRequest) async {
        let indices = request.spread.logicalIndices
        var candidates: [Int] = []
        for index in indices {
            guard !Task.isCancelled, pageRequest == request else { return }
            candidates += await preparePage(index, speculative: false)
        }
        // Only wait on a neighbor if the facing edge contains enough detail to match.
        for index in candidates where !indices.contains(index) {
            guard !Task.isCancelled, pageRequest == request else { return }
            _ = await preparePage(index, speculative: true)
        }
        guard !Task.isCancelled, pageRequest == request else { return }

        // Keep the entire old spread pinned through decoding, analysis and crop.
        // A superseded request cannot publish its images after a rapid jump.
        presentedSpread = request.spread
        pageFrames = pageFrames.filter { request.spread.contains($0.key) }
        pruneCache(around: session.currentPageIndex)
        if session.cropWhiteMargins { rebuildCroppedCacheForLoaded() }

        let first = request.spread.primaryIndex
        let last = indices.last ?? first
        for index in [last + 1, first - 1, last + 2, first - 2] where (0..<session.totalPages).contains(index) {
            guard !Task.isCancelled, pageRequest == request else { return }
            if loadedImages[index] == nil && !hasRoomForPrefetch { break }
            _ = await preparePage(index, speculative: true)
        }
    }

    // NSImage references held by the view survive NSCache eviction. Leave room
    // for another page of the same size when warming very large scans.
    private var hasRoomForPrefetch: Bool {
        let total = loadedImageCosts.values.reduce(0, +)
        let largest = loadedImageCosts.values.max() ?? 0
        return total + largest <= session.imageCacheBudgetBytes
    }

    private func preparePage(_ index: Int, speculative: Bool) async -> [Int] {
        await loadPage(index, speculative: speculative)
        guard !Task.isCancelled, session.autoJoinSpreads,
              let image = loadedImages[index]?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        return await session.inspectSpreadEdges(image, at: index)
    }

    private func loadImageIfNeeded(for pageIndex: Int) {
        guard pageLoadTasks[pageIndex] == nil, loadedImages[pageIndex] == nil else { return }
        Task {
            if session.layout.isContinuousScroll {
                await loadPage(pageIndex, speculative: false)
            } else {
                _ = await preparePage(pageIndex, speculative: false)
            }
        }
    }

    private func loadPage(_ pageIndex: Int, speculative: Bool) async {
        guard loadedImages[pageIndex] == nil, !failedPages.contains(pageIndex) else { return }
        if let existing = pageLoadTasks[pageIndex] {
            let loadError = await existing.task.value
            if let loadError, !Task.isCancelled, !speculative, loadedImages[pageIndex] == nil {
                failedPages.insert(pageIndex)
                session.errorBannerMessage = loadError.localizedDescription
                return
            }
            if loadedImages[pageIndex] != nil || failedPages.contains(pageIndex) || loadError != nil || Task.isCancelled {
                return
            }
        }
        let token = UUID()
        let task = Task<(any Error)?, Never> { @MainActor in
            defer {
                if pageLoadTasks[pageIndex]?.id == token {
                    pageLoadTasks.removeValue(forKey: pageIndex)
                }
            }
            do {
                let cgImage: CGImage
                switch session.engine {
                case .image(let imgEngine):
                    cgImage = try await imgEngine.decodedImage(at: pageIndex)
                case .epub(let epubEngine):
                    guard let image = try await epubEngine.decodedFixedImage(atSpineIndex: pageIndex) else {
                        throw DocumentError.invalidImage("Missing page image")
                    }
                    cgImage = image
                case .pdf:
                    return nil
                }
                guard !Task.isCancelled else { return nil }
                let shouldDetectCrop = session.cropWhiteMargins && !session.uniformMarginCrop && cropRects[pageIndex] == nil
                let detectedCrop: CGRect? = shouldDetectCrop
                    ? await Task.detached(priority: .userInitiated) {
                        ImageDecoder.detectWhiteMarginCropRect(for: cgImage)
                    }.value
                    : nil

                guard !Task.isCancelled, keepRange(around: session.currentPageIndex).contains(pageIndex) else { return nil }
                let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                loadedImages[pageIndex] = nsImg
                loadedImageCosts[pageIndex] = ImageCache.bitmapByteCost(of: cgImage)
                if let detectedCrop { cropRects[pageIndex] = detectedCrop }
                if session.cropWhiteMargins, let rect = activeCropRect(for: pageIndex) {
                    croppedImages[pageIndex] = buildCroppedImage(from: nsImg, normRect: rect)
                }
                pruneCache(around: session.currentPageIndex)
                return nil
            } catch {
                return Task.isCancelled ? nil : error
            }
        }
        pageLoadTasks[pageIndex] = PageLoadEntry(id: token, task: task)
        let loadError = await task.value
        if let loadError, !Task.isCancelled, !speculative, loadedImages[pageIndex] == nil {
            failedPages.insert(pageIndex)
            session.errorBannerMessage = loadError.localizedDescription
        }
    }

    private func copyPageToClipboard(pageIndex: Int) {
        Task {
            if let cg = try? await session.renderExportImage(forPage: pageIndex) {
                CanvasSupport.copyCGImageToClipboard(cg)
            }
        }
    }
}
