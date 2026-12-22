@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

enum ExportBatchTarget: String, CaseIterable, Identifiable {
    case imagesFolder = "Images Folder"
    case pdf = "PDF"
    case cbz = "CBZ"

    var id: String { rawValue }
}

struct ExportSheetLaunchConfig: Identifiable {
    let id = UUID()
    let initialMode: ExportOperation
    let leftPageIndex: Int
    let rightPageIndex: Int
    let batchIndices: [Int]
    let initialBatchTarget: ExportBatchTarget

    init(
        initialMode: ExportOperation,
        leftPageIndex: Int,
        rightPageIndex: Int,
        batchIndices: [Int],
        initialBatchTarget: ExportBatchTarget = .imagesFolder
    ) {
        self.initialMode = initialMode
        self.leftPageIndex = leftPageIndex
        self.rightPageIndex = rightPageIndex
        self.batchIndices = batchIndices
        self.initialBatchTarget = initialBatchTarget
    }
}

struct ExportSheetView: View {
    @Bindable var session: ReaderSession
    let config: ExportSheetLaunchConfig
    @Environment(\.dismiss) private var dismiss

    @State private var operation: ExportOperation
    @State private var leftPageIndex: Int
    @State private var rightPageIndex: Int
    @State private var format: ExportImageFormat = .png
    @State private var jpegQuality: Double = 0.92
    @State private var pdfDPI: Double = 300
    @State private var gutterPixels: Int = 0
    @State private var scalingMode: SpreadScalingMode = .preserveSourceResolution
    @State private var alignment: SpreadVerticalAlignment = .center
    @State private var backgroundChoice: BackgroundPreset = .white
    @State private var leftCrop = EdgeInsetsPx.zero
    @State private var rightCrop = EdgeInsetsPx.zero
    @State private var leftSourceSize: CGSize = .zero
    @State private var rightSourceSize: CGSize = .zero

    @State private var rangeText: String = ""
    @State private var batchTarget: ExportBatchTarget = .imagesFolder

    @State private var previewImage: NSImage?
    @State private var previewError: String?
    @State private var outputSizeText: String = "—"
    @State private var statusMessage: String?
    @State private var isCancelling = false
    @State private var exportProgress: Double = 0
    @State private var lastReportedProgressCount = 0
    @State private var previewTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?
    @State private var autoTrimTask: Task<Void, Never>?
    @State private var clipboardTask: Task<Void, Never>?

    private var isExporting: Bool { exportTask != nil }

    private struct ExportSettings: Sendable {
        let operation: ExportOperation
        let leftPageIndex: Int
        let rightPageIndex: Int
        let format: ExportImageFormat
        let jpegQuality: Double
        let pdfDPI: Double
        let spreadOptions: SpreadCompositionOptions

        var outputFormat: ExportImageFormat { format == .original ? .png : format }
        var backgroundColor: RGBAColor { spreadOptions.backgroundColor }
    }

    private var exportSettings: ExportSettings {
        ExportSettings(
            operation: operation,
            leftPageIndex: leftPageIndex,
            rightPageIndex: rightPageIndex,
            format: format,
            jpegQuality: jpegQuality,
            pdfDPI: pdfDPI,
            spreadOptions: currentSpreadOptions()
        )
    }

    enum BackgroundPreset: String, CaseIterable, Identifiable {
        case white = "White"
        case black = "Black"
        case transparent = "Transparent"
        var id: String { rawValue }
        var rgba: RGBAColor {
            switch self {
            case .white: return .white
            case .black: return .black
            case .transparent: return .transparent
            }
        }
    }

    init(session: ReaderSession, config: ExportSheetLaunchConfig) {
        self.session = session
        self.config = config
        _operation = State(initialValue: config.initialMode)
        _leftPageIndex = State(initialValue: config.leftPageIndex)
        _rightPageIndex = State(initialValue: config.rightPageIndex)
        _batchTarget = State(initialValue: config.initialBatchTarget)
        let formattedRange = PageRangeParser.format(config.batchIndices)
        _rangeText = State(initialValue: formattedRange.isEmpty ? "\(config.leftPageIndex + 1)" : formattedRange)

        let prefs = session.preferences.data
        if prefs.lastExportFormat != .original {
            _format = State(initialValue: prefs.lastExportFormat)
        } else {
            _format = State(initialValue: .png)
        }
        _jpegQuality = State(initialValue: prefs.lastExportJPEGQuality)
        _pdfDPI = State(initialValue: prefs.lastExportPDFDPI)
        if config.initialMode == .spread, let spread = session.currentSpread,
           session.isJoinedSpread(spread),
           spread.visualIndices(direction: session.direction) == [config.leftPageIndex, config.rightPageIndex] {
            _gutterPixels = State(initialValue: 0)
            _scalingMode = State(initialValue: .matchMaxHeight)
        } else {
            _gutterPixels = State(initialValue: prefs.lastExportGutter)
        }
    }

    private var canCopyCurrent: Bool {
        if operation == .spread {
            return session.canRenderSpreadExport(leftPageIndex: leftPageIndex, rightPageIndex: rightPageIndex)
        }
        return session.canRenderExport(forPage: leftPageIndex)
    }

    private var canPerformSingleExport: Bool {
        if operation == .original {
            return session.canExportOriginal(forPage: leftPageIndex)
        }
        return canCopyCurrent
    }

    var availableOperations: [ExportOperation] {
        var ops: [ExportOperation] = []
        if session.canExportOriginal(forPage: leftPageIndex) {
            ops.append(.original)
        }
        if session.capabilities.supportsRenderedExport {
            ops.append(.renderedPage)
        }
        if session.capabilities.supportsSpreadExport && session.totalPages >= 2 {
            ops.append(.spread)
        }
        return ops.isEmpty ? [.renderedPage] : ops
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Export")
                    .font(.headline)
                Spacer()
                Picker("Operation", selection: $operation) {
                    ForEach(availableOperations) { op in
                        Text(op == .renderedPage && session.metadata.format.isEPUB && !session.canExportOriginal(forPage: leftPageIndex) ? "Visible Area" : op.displayName).tag(op)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 420)
                Spacer()
                Button("Close") {
                    previewTask?.cancel()
                    exportTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            HStack(spacing: 0) {
                // Live Preview Pane
                VStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.secondary.opacity(0.08))
                        if let previewImage {
                            Image(nsImage: previewImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .padding(12)
                                .overlay {
                                    if operation == .spread && leftSourceSize.width > 0 && rightSourceSize.width > 0 {
                                        SpreadInteractiveCropOverlay(
                                            previewImageSize: previewImage.size,
                                            leftSourceSize: leftSourceSize,
                                            rightSourceSize: rightSourceSize,
                                            gutterPixels: gutterPixels,
                                            scalingMode: scalingMode,
                                            alignment: alignment,
                                            leftCrop: $leftCrop,
                                            rightCrop: $rightCrop
                                        )
                                        .padding(12)
                                    }
                                }
                        } else if let previewError {
                            ContentUnavailableView(
                                "Preview Unavailable",
                                systemImage: "photo.badge.exclamationmark",
                                description: Text(previewError)
                            )
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    HStack {
                        Text("Output: \(outputSizeText)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if operation == .original {
                            Text("Lossless original bytes (no re-encoding)")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if operation == .spread {
                            Text("Drag handles on preview to crop edges")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()

                Divider()

                // Controls Pane
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        pageSelectionSection

                        if operation == .spread {
                            spreadOptionsSection
                        }

                        if operation != .original {
                            formatAndResolutionSection
                        }

                        if operation != .spread && session.totalPages > 1 && session.supportsRangeExport {
                            rangeExportSection
                        }

                        if let statusMessage {
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if isExporting {
                            HStack {
                                ProgressView(value: exportProgress)
                                Button(isCancelling ? "Cancelling…" : "Cancel") {
                                    isCancelling = true
                                    statusMessage = "Cancelling export…"
                                    exportTask?.cancel()
                                }
                                .controlSize(.small)
                                .disabled(isCancelling)
                            }
                        }
                    }
                    .padding(16)
                }
                .frame(width: 340)
            }

            Divider()

            HStack {
                if operation != .spread && session.totalPages > 1 && session.supportsRangeExport {
                    Button("Export Range (\(batchTarget.rawValue))…") {
                        runRangeExport()
                    }
                    .disabled(isExporting)
                }

                Spacer()

                Button("Copy to Clipboard") {
                    copyResultToClipboard()
                }
                .disabled(isExporting || !canCopyCurrent)

                Button("Save As…") {
                    runSingleFileExport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting || !canPerformSingleExport)
            }
            .padding()
        }
        .frame(width: 940, height: 640)
        .onChange(of: operation) { _, _ in
            clampOperationAndFormat()
            refreshPreview(debounced: false)
        }
        .onChange(of: leftPageIndex) { _, _ in
            clampOperationAndFormat()
            refreshPreview(debounced: false)
        }
        .onChange(of: rightPageIndex) { _, _ in refreshPreview(debounced: false) }
        .onChange(of: gutterPixels) { _, _ in refreshPreview(debounced: true) }
        .onChange(of: scalingMode) { _, _ in refreshPreview(debounced: false) }
        .onChange(of: alignment) { _, _ in refreshPreview(debounced: false) }
        .onChange(of: backgroundChoice) { _, _ in refreshPreview(debounced: false) }
        .onChange(of: leftCrop) { _, _ in refreshPreview(debounced: true) }
        .onChange(of: rightCrop) { _, _ in refreshPreview(debounced: true) }
        .onChange(of: pdfDPI) { _, _ in refreshPreview(debounced: true) }
        .task {
            clampOperationAndFormat()
            refreshPreview(debounced: false)
        }
        .onDisappear {
            previewTask?.cancel()
            exportTask?.cancel()
            autoTrimTask?.cancel()
            clipboardTask?.cancel()
        }
    }

    @ViewBuilder
    private var pageSelectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(operation == .spread ? "Pages (Left / Right Visual Order)" : "Page")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if operation == .spread {
                HStack(spacing: 6) {
                    PageNumberStepperField(label: "L", pageIndex: $leftPageIndex, totalPages: session.totalPages)
                    Button {
                        swap(&leftPageIndex, &rightPageIndex)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .help("Swap Left and Right Pages")
                    PageNumberStepperField(label: "R", pageIndex: $rightPageIndex, totalPages: session.totalPages)
                }
            } else if session.metadata.format == .epubReflowable {
                Text("Section \(session.activePageIndex + 1) · visible reading area")
                    .font(.callout)
            } else {
                PageNumberStepperField(label: "Page", pageIndex: $leftPageIndex, totalPages: session.totalPages)
            }
        }
    }

    @ViewBuilder
    private var spreadOptionsSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 10) {
            Text("Spread Composition")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack {
                Text("Gutter")
                Spacer()
                Stepper("\(gutterPixels) px", value: $gutterPixels, in: 0...400, step: 8)
            }

            Picker("Scaling", selection: $scalingMode) {
                ForEach(SpreadScalingMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Picker("Vertical Alignment", selection: $alignment) {
                ForEach(SpreadVerticalAlignment.allCases) { align in
                    Text(align.displayName).tag(align)
                }
            }

            Picker("Background", selection: $backgroundChoice) {
                ForEach(BackgroundPreset.allCases) { bg in
                    Text(bg.rawValue).tag(bg)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Button("Auto-Trim Margins") {
                    autoTrimSpreadMargins()
                }
                .controlSize(.small)
                Spacer()
                if leftCrop != .zero || rightCrop != .zero {
                    Button("Reset Crops") {
                        leftCrop = .zero
                        rightCrop = .zero
                    }
                    .controlSize(.small)
                }
            }

            DisclosureGroup("Crop Edges (px)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Left Page").font(.caption2).foregroundStyle(.secondary)
                    cropGrid(crop: $leftCrop, sourceSize: leftSourceSize)
                    Text("Right Page").font(.caption2).foregroundStyle(.secondary)
                    cropGrid(crop: $rightCrop, sourceSize: rightSourceSize)
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var formatAndResolutionSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 10) {
            Text("Format & Resolution")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("Format", selection: $format) {
                ForEach([ExportImageFormat.png, .jpeg, .tiff]) { fmt in
                    Text(fmt.displayName).tag(fmt)
                }
            }
            .pickerStyle(.segmented)

            if format == .jpeg {
                HStack {
                    Text("JPEG Quality")
                    Slider(value: $jpegQuality, in: 0.4...1.0, step: 0.02)
                    Text("\(Int((jpegQuality * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 38)
                }
            }

            if session.capabilities.supportsPDFDPIExport {
                HStack {
                    Text("PDF DPI")
                    Spacer()
                    Picker("", selection: $pdfDPI) {
                        Text("72 DPI").tag(72.0)
                        Text("150 DPI").tag(150.0)
                        Text("300 DPI").tag(300.0)
                        Text("600 DPI").tag(600.0)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }
    }

    @ViewBuilder
    private var rangeExportSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Batch / Subset Export")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            TextField("Pages (e.g. 1-5, 8, 12-14)", text: $rangeText)
                .textFieldStyle(.roundedBorder)

            Picker("Target", selection: $batchTarget) {
                ForEach(ExportBatchTarget.allCases) { target in
                    Text(target.rawValue).tag(target)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private func cropGrid(crop: Binding<EdgeInsetsPx>, sourceSize: CGSize) -> some View {
        let maxX = sourceSize.width > 0 ? max(0, Int((sourceSize.width * 0.45).rounded(.down))) : 2000
        let maxY = sourceSize.height > 0 ? max(0, Int((sourceSize.height * 0.45).rounded(.down))) : 2000
        return Grid(horizontalSpacing: 6, verticalSpacing: 4) {
            GridRow {
                Stepper("T:\(crop.wrappedValue.top)", value: crop.top, in: 0...maxY, step: 10)
                Stepper("B:\(crop.wrappedValue.bottom)", value: crop.bottom, in: 0...maxY, step: 10)
            }
            GridRow {
                Stepper("L:\(crop.wrappedValue.left)", value: crop.left, in: 0...maxX, step: 10)
                Stepper("R:\(crop.wrappedValue.right)", value: crop.right, in: 0...maxX, step: 10)
            }
        }
        .font(.caption2)
    }

    private func clampedCrop(_ crop: EdgeInsetsPx, for sourceSize: CGSize) -> EdgeInsetsPx {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return crop }
        let maxX = max(0, Int((sourceSize.width * 0.45).rounded(.down)))
        let maxY = max(0, Int((sourceSize.height * 0.45).rounded(.down)))
        return EdgeInsetsPx(
            top: min(max(0, crop.top), maxY),
            left: min(max(0, crop.left), maxX),
            bottom: min(max(0, crop.bottom), maxY),
            right: min(max(0, crop.right), maxX)
        )
    }

    private func currentSpreadOptions() -> SpreadCompositionOptions {
        SpreadCompositionOptions(
            gutterPixels: gutterPixels,
            scalingMode: scalingMode,
            alignment: alignment,
            backgroundColor: backgroundChoice.rgba,
            leftCrop: leftCrop,
            rightCrop: rightCrop
        )
    }

    private func clampOperationAndFormat() {
        let ops = availableOperations
        if !ops.contains(operation), let first = ops.first {
            operation = first
        }
        if operation == .original {
            if format != .original {
                format = .original
            }
        } else if format == .original {
            let saved = session.preferences.data.lastExportFormat
            format = saved == .original ? .png : saved
        }
    }

    private func autoTrimSpreadMargins() {
        autoTrimTask?.cancel()
        let lIdx = leftPageIndex
        let rIdx = rightPageIndex
        let dpi = min(144.0, pdfDPI)
        let lSize = leftSourceSize
        let rSize = rightSourceSize
        autoTrimTask = Task {
            do {
                let leftCG = try await session.renderExportImage(forPage: lIdx, pdfDPI: dpi, backgroundColor: .white)
                try Task.checkCancellation()
                let rightCG = try await session.renderExportImage(forPage: rIdx, pdfDPI: dpi, backgroundColor: .white)
                try Task.checkCancellation()
                let (lInsets, rInsets) = try await ExportService.runCancellable {
                    let lNorm = ImageDecoder.detectWhiteMarginCropRect(for: leftCG)
                    let rNorm = ImageDecoder.detectWhiteMarginCropRect(for: rightCG)
                    let lFullW = lSize.width > 0 ? Int(lSize.width) : leftCG.width
                    let lFullH = lSize.height > 0 ? Int(lSize.height) : leftCG.height
                    let rFullW = rSize.width > 0 ? Int(rSize.width) : rightCG.width
                    let rFullH = rSize.height > 0 ? Int(rSize.height) : rightCG.height
                    return (
                        Self.insetsFromNormalized(lNorm, width: lFullW, height: lFullH),
                        Self.insetsFromNormalized(rNorm, width: rFullW, height: rFullH)
                    )
                }
                guard !Task.isCancelled, leftPageIndex == lIdx, rightPageIndex == rIdx else { return }
                leftCrop = lInsets
                rightCrop = rInsets
            } catch is CancellationError {
                return
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    nonisolated private static func insetsFromNormalized(_ rect: CGRect, width: Int, height: Int) -> EdgeInsetsPx {
        let left = max(0, Int((rect.minX * Double(width)).rounded()))
        let top = max(0, Int((rect.minY * Double(height)).rounded()))
        let right = max(0, width - Int((rect.maxX * Double(width)).rounded()))
        let bottom = max(0, height - Int((rect.maxY * Double(height)).rounded()))
        return EdgeInsetsPx(top: top, left: left, bottom: bottom, right: right)
    }

    private func configurePanelInitialDirectory(_ panel: NSSavePanel) {
        if let dir = CanvasSupport.resolveExportDirectoryURL(from: session.preferences) {
            panel.directoryURL = dir
        }
    }

    private func persistExportPreferences(_ settings: ExportSettings, directoryURL: URL) {
        var data = session.preferences.data
        data.lastExportJPEGQuality = settings.jpegQuality
        data.lastExportPDFDPI = settings.pdfDPI
        data.lastExportGutter = settings.spreadOptions.gutterPixels
        if settings.format != .original {
            data.lastExportFormat = settings.format
        }
        session.preferences.data = data
        CanvasSupport.saveExportDirectoryBookmark(directoryURL, to: session.preferences)
    }

    private func refreshPreview(debounced: Bool) {
        previewTask?.cancel()
        statusMessage = nil
        previewError = nil
        if !debounced {
            previewImage = nil
        }

        let op = operation
        let leftIdx = leftPageIndex
        let rightIdx = rightPageIndex
        let dpi = pdfDPI
        let previewDPI = session.capabilities.supportsPDFDPIExport ? min(144.0, dpi) : dpi
        let bg = backgroundChoice.rgba
        let spreadOpts = currentSpreadOptions()

        previewTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(70))
            }
            guard !Task.isCancelled else { return }

            do {
                switch op {
                case .original:
                    let payload = try await session.originalExportPayload(forPage: leftIdx)
                    guard !Task.isCancelled else { return }
                    guard let payload else {
                        let msg = "Original asset is not available for this page."
                        statusMessage = msg
                        previewError = msg
                        return
                    }
                    guard let cg = try? ImageDecoder.decodeThumbnail(data: payload.data, maxPixelSize: 900) else {
                        let msg = "Unable to preview original image (\(payload.fileExtension.uppercased()))."
                        statusMessage = msg
                        previewError = msg
                        outputSizeText = "\(payload.data.count) bytes (\(payload.fileExtension.uppercased()))"
                        return
                    }
                    let dims = (try? ImageDecoder.readImageSize(data: payload.data)) ?? PixelDimensions(width: cg.width, height: cg.height)
                    guard !Task.isCancelled else { return }
                    previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    outputSizeText = "\(dims.width) × \(dims.height) px (\(payload.fileExtension.uppercased()))"
                case .renderedPage:
                    let cg = try await session.renderExportImage(
                        forPage: leftIdx,
                        pdfDPI: previewDPI,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    let targetW = Int((Double(cg.width) * (dpi / previewDPI)).rounded())
                    let targetH = Int((Double(cg.height) * (dpi / previewDPI)).rounded())
                    previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    outputSizeText = session.capabilities.supportsPDFDPIExport
                        ? "\(targetW) × \(targetH) px (@\(Int(dpi)) DPI)"
                        : "\(cg.width) × \(cg.height) px"
                case .spread:
                    let leftCG = try await session.renderExportImage(
                        forPage: leftIdx,
                        pdfDPI: previewDPI,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    let rightCG = try await session.renderExportImage(
                        forPage: rightIdx,
                        pdfDPI: previewDPI,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    let scaleBack = dpi / previewDPI
                    let fullLeftW = Int((Double(leftCG.width) * scaleBack).rounded())
                    let fullLeftH = Int((Double(leftCG.height) * scaleBack).rounded())
                    let fullRightW = Int((Double(rightCG.width) * scaleBack).rounded())
                    let fullRightH = Int((Double(rightCG.height) * scaleBack).rounded())
                    leftSourceSize = CGSize(width: fullLeftW, height: fullLeftH)
                    rightSourceSize = CGSize(width: fullRightW, height: fullRightH)
                    let clampedLeft = clampedCrop(leftCrop, for: leftSourceSize)
                    let clampedRight = clampedCrop(rightCrop, for: rightSourceSize)
                    if clampedLeft != leftCrop { leftCrop = clampedLeft }
                    if clampedRight != rightCrop { rightCrop = clampedRight }
                    let effectiveSpreadOpts = SpreadCompositionOptions(
                        gutterPixels: spreadOpts.gutterPixels,
                        scalingMode: spreadOpts.scalingMode,
                        alignment: spreadOpts.alignment,
                        backgroundColor: spreadOpts.backgroundColor,
                        leftCrop: clampedLeft,
                        rightCrop: clampedRight
                    )

                    let previewOpts = SpreadCompositionOptions(
                        gutterPixels: max(0, Int((Double(effectiveSpreadOpts.gutterPixels) / scaleBack).rounded())),
                        scalingMode: effectiveSpreadOpts.scalingMode,
                        alignment: effectiveSpreadOpts.alignment,
                        backgroundColor: effectiveSpreadOpts.backgroundColor,
                        leftCrop: scaleInsets(effectiveSpreadOpts.leftCrop, by: 1.0 / scaleBack),
                        rightCrop: scaleInsets(effectiveSpreadOpts.rightCrop, by: 1.0 / scaleBack)
                    )
                    let comp = try await ExportService.runCancellable {
                        try SpreadCompositor.composite(left: leftCG, right: rightCG, options: previewOpts)
                    }
                    guard !Task.isCancelled else { return }
                    let fullLayout = SpreadCompositor.computeLayout(
                        leftSize: CGSize(
                            width: max(1, fullLeftW - effectiveSpreadOpts.leftCrop.left - effectiveSpreadOpts.leftCrop.right),
                            height: max(1, fullLeftH - effectiveSpreadOpts.leftCrop.top - effectiveSpreadOpts.leftCrop.bottom)
                        ),
                        rightSize: CGSize(
                            width: max(1, fullRightW - effectiveSpreadOpts.rightCrop.left - effectiveSpreadOpts.rightCrop.right),
                            height: max(1, fullRightH - effectiveSpreadOpts.rightCrop.top - effectiveSpreadOpts.rightCrop.bottom)
                        ),
                        options: effectiveSpreadOpts
                    )
                    previewImage = NSImage(cgImage: comp, size: NSSize(width: comp.width, height: comp.height))
                    outputSizeText = "\(fullLayout.canvasWidth) × \(fullLayout.canvasHeight) px"
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = error.localizedDescription
                previewError = error.localizedDescription
            }
        }
    }

    private func scaleInsets(_ insets: EdgeInsetsPx, by factor: Double) -> EdgeInsetsPx {
        EdgeInsetsPx(
            top: Int((Double(insets.top) * factor).rounded()),
            left: Int((Double(insets.left) * factor).rounded()),
            bottom: Int((Double(insets.bottom) * factor).rounded()),
            right: Int((Double(insets.right) * factor).rounded())
        )
    }

    private func runSingleFileExport() {
        guard !isExporting else { return }
        let settings = exportSettings

        let panel = NSSavePanel()
        configurePanelInitialDirectory(panel)
        let title = session.metadata.title
        let sourceURL = session.sourceURL

        switch settings.operation {
        case .original:
            let ext = session.originalFileExtension(forPage: settings.leftPageIndex) ?? "png"
            panel.nameFieldStringValue = ExportNaming.singlePageFilename(
                bookTitle: title, oneBasedPage: settings.leftPageIndex + 1, fileExtension: ext
            )
        case .renderedPage:
            if let type = settings.outputFormat.utType { panel.allowedContentTypes = [type] }
            panel.nameFieldStringValue = ExportNaming.singlePageFilename(
                bookTitle: title, oneBasedPage: settings.leftPageIndex + 1,
                fileExtension: settings.outputFormat.fileExtension
            )
        case .spread:
            if let type = settings.outputFormat.utType { panel.allowedContentTypes = [type] }
            panel.nameFieldStringValue = ExportNaming.spreadFilename(
                bookTitle: title,
                logicalFirstOneBased: min(settings.leftPageIndex, settings.rightPageIndex) + 1,
                logicalSecondOneBased: max(settings.leftPageIndex, settings.rightPageIndex) + 1,
                fileExtension: settings.outputFormat.fileExtension
            )
        }

        // Present NSSavePanel before reading large payloads from disk/archive.
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let activeSession = session
        startExport(message: "Exporting…", cancellationMessage: "Export cancelled.") {
            if settings.operation == .original {
                guard let payload = try await activeSession.originalExportPayload(forPage: settings.leftPageIndex) else {
                    throw DocumentError.exportFailed("Original asset export is not available for this page.")
                }
                try Task.checkCancellation()
                try await ExportService.runCancellable {
                    try ExportService.exportOriginalBytes(payload.data, to: destination, sourceDocumentURL: sourceURL)
                }
            } else {
                let image = try await renderExport(settings)
                try Task.checkCancellation()
                try await ExportService.runCancellable {
                    try ExportService.exportRenderedImage(
                        image, format: settings.outputFormat, jpegQuality: settings.jpegQuality,
                        to: destination, sourceDocumentURL: sourceURL
                    )
                }
            }
            persistExportPreferences(settings, directoryURL: destination.deletingLastPathComponent())
            return "Saved to \(destination.lastPathComponent)."
        }
    }

    private func runRangeExport() {
        guard !isExporting else { return }
        let indices: [Int]
        do {
            indices = try PageRangeParser.parse(rangeText, totalPages: session.totalPages)
            try session.validateRangeExport(indices)
        } catch {
            statusMessage = error.localizedDescription
            return
        }

        let settings = exportSettings
        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL
        let activeSession = session
        let renderPage: @Sendable (Int) async throws -> CGImage = { pageIndex in
            try await activeSession.renderExportImage(
                forPage: pageIndex, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
            )
        }

        switch batchTarget {
        case .imagesFolder:
            let panel = NSOpenPanel()
            configurePanelInitialDirectory(panel)
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Selected Here"
            guard panel.runModal() == .OK, let dirURL = panel.url else { return }

            startExport(message: "Exporting \(indices.count) pages…", cancellationMessage: "Batch export cancelled.") {
                _ = try await ExportService.batchExport(
                    itemCount: indices.count,
                    destinationDirectory: dirURL,
                    sourceDocumentURL: sourceURL,
                    progress: progressReporter("Exported"),
                    itemHandler: { i, folder in
                        let pageIndex = indices[i]
                        let data: Data
                        let fileExtension: String
                        if settings.operation == .original {
                            guard let payload = try await activeSession.originalExportPayload(forPage: pageIndex) else {
                                throw DocumentError.exportFailed("Original asset is not available for page \(pageIndex + 1).")
                            }
                            try Task.checkCancellation()
                            (data, fileExtension) = payload
                        } else {
                            let image = try await renderPage(pageIndex)
                            try Task.checkCancellation()
                            data = try ExportService.encodeImage(
                                image, format: settings.outputFormat, jpegQuality: settings.jpegQuality
                            )
                            fileExtension = settings.outputFormat.fileExtension
                        }
                        let filename = ExportNaming.singlePageFilename(
                            bookTitle: bookTitle, oneBasedPage: pageIndex + 1, fileExtension: fileExtension
                        )
                        return try ExportService.exportNewFile(
                            data, named: filename, in: folder, sourceDocumentURL: sourceURL
                        )
                    }
                )
                persistExportPreferences(settings, directoryURL: dirURL)
                return "Exported \(indices.count) files."
            }

        case .pdf:
            let panel = NSSavePanel()
            configurePanelInitialDirectory(panel)
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = "\(ExportNaming.sanitizeBookTitle(bookTitle))_subset.pdf"
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            startExport(
                message: "Creating PDF subset (\(indices.count) pages)…",
                cancellationMessage: "PDF subset export cancelled."
            ) {
                try await DocumentSubsetExporter.exportSubsetPDF(
                    pageIndices: indices,
                    engine: activeSession.engine,
                    sourceURL: sourceURL,
                    destinationURL: dest,
                    renderPage: renderPage,
                    progress: progressReporter("Processed")
                )
                persistExportPreferences(settings, directoryURL: dest.deletingLastPathComponent())
                return "Saved subset PDF to \(dest.lastPathComponent)."
            }

        case .cbz:
            let panel = NSSavePanel()
            configurePanelInitialDirectory(panel)
            panel.allowedContentTypes = [UTType(filenameExtension: "cbz") ?? .zip]
            panel.nameFieldStringValue = "\(ExportNaming.sanitizeBookTitle(bookTitle))_subset.cbz"
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            startExport(
                message: "Creating CBZ subset (\(indices.count) pages)…",
                cancellationMessage: "CBZ subset export cancelled."
            ) {
                try await DocumentSubsetExporter.exportSubsetCBZ(
                    pageIndices: indices,
                    sourceURL: sourceURL,
                    destinationURL: dest,
                    format: settings.outputFormat,
                    jpegQuality: settings.jpegQuality,
                    preferOriginal: settings.operation == .original,
                    requireOriginal: settings.operation == .original,
                    originalPayload: { try await activeSession.originalExportPayload(forPage: $0) },
                    renderPage: renderPage,
                    progress: progressReporter("Packed")
                )
                persistExportPreferences(settings, directoryURL: dest.deletingLastPathComponent())
                return "Saved subset CBZ to \(dest.lastPathComponent)."
            }
        }
    }

    private func startExport(
        message: String,
        cancellationMessage: String,
        work: @escaping @MainActor () async throws -> String
    ) {
        guard !isExporting else { return }
        isCancelling = false
        exportProgress = 0
        lastReportedProgressCount = 0
        statusMessage = message
        exportTask = Task {
            defer {
                isCancelling = false
                exportTask = nil
            }
            do {
                statusMessage = try await work()
            } catch is CancellationError {
                statusMessage = cancellationMessage
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func progressReporter(_ verb: String) -> @Sendable (Int, Int) -> Void {
        { done, total in
            Task { @MainActor in
                guard isExporting, !isCancelling, done >= lastReportedProgressCount else { return }
                lastReportedProgressCount = done
                exportProgress = Double(done) / Double(max(1, total))
                statusMessage = "\(verb) \(done) of \(total)…"
            }
        }
    }

    private func renderExport(_ settings: ExportSettings) async throws -> CGImage {
        try Task.checkCancellation()
        let left = try await session.renderExportImage(
            forPage: settings.leftPageIndex, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
        )
        try Task.checkCancellation()
        guard settings.operation == .spread else { return left }
        let right = try await session.renderExportImage(
            forPage: settings.rightPageIndex, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
        )
        try Task.checkCancellation()
        return try await ExportService.runCancellable {
            try SpreadCompositor.composite(left: left, right: right, options: settings.spreadOptions)
        }
    }

    private func copyResultToClipboard() {
        clipboardTask?.cancel()
        let settings = exportSettings
        clipboardTask = Task {
            do {
                let image = try await renderExport(settings)
                try Task.checkCancellation()
                CanvasSupport.copyCGImageToClipboard(image)
                statusMessage = "Copied image to clipboard."
            } catch is CancellationError {
                return
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }
}
