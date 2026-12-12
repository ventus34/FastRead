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
    @State private var outputSizeText: String = "—"
    @State private var statusMessage: String?
    @State private var isExporting = false
    @State private var isCancelling = false
    @State private var exportProgress: Double = 0
    @State private var previewTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?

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

        let prefs = AppPreferences.shared.data
        if let savedFmt = ExportImageFormat(rawValue: prefs.lastExportFormat), savedFmt != .original {
            _format = State(initialValue: savedFmt)
        } else {
            _format = State(initialValue: .png)
        }
        _jpegQuality = State(initialValue: prefs.lastExportJPEGQuality)
        _pdfDPI = State(initialValue: prefs.lastExportPDFDPI)
        _gutterPixels = State(initialValue: prefs.lastExportGutter)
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
                        Text(op.displayName).tag(op)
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
                                            leftCrop: $leftCrop,
                                            rightCrop: $rightCrop
                                        )
                                        .padding(12)
                                    }
                                }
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

                        if operation != .spread && session.totalPages > 1 {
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
                if operation != .spread && session.totalPages > 1 {
                    Button("Export Range (\(batchTarget.rawValue))…") {
                        runRangeExport()
                    }
                    .disabled(isExporting)
                }

                Spacer()

                Button("Copy to Clipboard") {
                    copyResultToClipboard()
                }
                .disabled(isExporting)

                Button("Save As…") {
                    runSingleFileExport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting)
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
                    cropGrid(crop: $leftCrop)
                    Text("Right Page").font(.caption2).foregroundStyle(.secondary)
                    cropGrid(crop: $rightCrop)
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

    private func cropGrid(crop: Binding<EdgeInsetsPx>) -> some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 4) {
            GridRow {
                Stepper("T:\(crop.wrappedValue.top)", value: crop.top, in: 0...2000, step: 10)
                Stepper("B:\(crop.wrappedValue.bottom)", value: crop.bottom, in: 0...2000, step: 10)
            }
            GridRow {
                Stepper("L:\(crop.wrappedValue.left)", value: crop.left, in: 0...2000, step: 10)
                Stepper("R:\(crop.wrappedValue.right)", value: crop.right, in: 0...2000, step: 10)
            }
        }
        .font(.caption2)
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
            if let saved = ExportImageFormat(rawValue: AppPreferences.shared.data.lastExportFormat),
               saved != .original {
                format = saved
            } else {
                format = .png
            }
        }
    }

    private func autoTrimSpreadMargins() {
        let lIdx = leftPageIndex
        let rIdx = rightPageIndex
        let dpi = min(144.0, pdfDPI)
        let lSize = leftSourceSize
        let rSize = rightSourceSize
        Task {
            do {
                let leftCG = try await session.renderExportImage(forPage: lIdx, pdfDPI: dpi, backgroundColor: .white)
                let rightCG = try await session.renderExportImage(forPage: rIdx, pdfDPI: dpi, backgroundColor: .white)
                let (lInsets, rInsets) = await Task.detached(priority: .userInitiated) {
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
                }.value
                leftCrop = lInsets
                rightCrop = rInsets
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
        let prefs = AppPreferences.shared.data
        if let bookmark = prefs.lastExportDirectoryBookmark {
            var isStale = false
            if let restored = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), FileManager.default.fileExists(atPath: restored.path) {
                panel.directoryURL = restored
                return
            }
        }
        if let path = prefs.lastExportDirectoryPath,
           FileManager.default.fileExists(atPath: path) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    private func persistExportPreferences(_ settings: ExportSettings, directoryURL: URL) {
        var data = AppPreferences.shared.data
        data.lastExportJPEGQuality = settings.jpegQuality
        data.lastExportPDFDPI = settings.pdfDPI
        data.lastExportGutter = settings.spreadOptions.gutterPixels
        if settings.format != .original {
            data.lastExportFormat = settings.format.rawValue
        }
        data.lastExportDirectoryPath = directoryURL.path
        data.lastExportDirectoryBookmark = try? directoryURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        AppPreferences.shared.data = data
    }

    private func refreshPreview(debounced: Bool) {
        previewTask?.cancel()
        statusMessage = nil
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
                    if let payload = try await session.originalExportPayload(forPage: leftIdx),
                       !Task.isCancelled,
                       let cg = try? ImageDecoder.decodeThumbnail(data: payload.data, maxPixelSize: 900) {
                        let dims = (try? ImageDecoder.readImageSize(data: payload.data)) ?? PixelDimensions(width: cg.width, height: cg.height)
                        guard !Task.isCancelled else { return }
                        previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        outputSizeText = "\(dims.width) × \(dims.height) px (\(payload.fileExtension.uppercased()))"
                    }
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

                    let previewOpts = SpreadCompositionOptions(
                        gutterPixels: max(0, Int((Double(spreadOpts.gutterPixels) / scaleBack).rounded())),
                        scalingMode: spreadOpts.scalingMode,
                        alignment: spreadOpts.alignment,
                        backgroundColor: spreadOpts.backgroundColor,
                        leftCrop: scaleInsets(spreadOpts.leftCrop, by: 1.0 / scaleBack),
                        rightCrop: scaleInsets(spreadOpts.rightCrop, by: 1.0 / scaleBack)
                    )
                    let comp = try await Task.detached(priority: .userInitiated) {
                        try SpreadCompositor.composite(left: leftCG, right: rightCG, options: previewOpts)
                    }.value
                    guard !Task.isCancelled else { return }
                    let fullLayout = SpreadCompositor.computeLayout(
                        leftSize: CGSize(
                            width: max(1, fullLeftW - spreadOpts.leftCrop.left - spreadOpts.leftCrop.right),
                            height: max(1, fullLeftH - spreadOpts.leftCrop.top - spreadOpts.leftCrop.bottom)
                        ),
                        rightSize: CGSize(
                            width: max(1, fullRightW - spreadOpts.rightCrop.left - spreadOpts.rightCrop.right),
                            height: max(1, fullRightH - spreadOpts.rightCrop.top - spreadOpts.rightCrop.bottom)
                        ),
                        options: spreadOpts
                    )
                    previewImage = NSImage(cgImage: comp, size: NSSize(width: comp.width, height: comp.height))
                    outputSizeText = "\(fullLayout.canvasWidth) × \(fullLayout.canvasHeight) px"
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = error.localizedDescription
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

        Task {
            do {
                let originalData: Data?
                switch settings.operation {
                case .original:
                    guard let payload = try await session.originalExportPayload(forPage: settings.leftPageIndex) else {
                        throw DocumentError.exportFailed("Original asset export is not available for this page.")
                    }
                    originalData = payload.data
                    panel.nameFieldStringValue = ExportNaming.singlePageFilename(
                        bookTitle: title, oneBasedPage: settings.leftPageIndex + 1, fileExtension: payload.fileExtension
                    )
                case .renderedPage:
                    originalData = nil
                    if let type = settings.outputFormat.utType { panel.allowedContentTypes = [type] }
                    panel.nameFieldStringValue = ExportNaming.singlePageFilename(
                        bookTitle: title, oneBasedPage: settings.leftPageIndex + 1,
                        fileExtension: settings.outputFormat.fileExtension
                    )
                case .spread:
                    originalData = nil
                    if let type = settings.outputFormat.utType { panel.allowedContentTypes = [type] }
                    panel.nameFieldStringValue = ExportNaming.spreadFilename(
                        bookTitle: title,
                        logicalFirstOneBased: min(settings.leftPageIndex, settings.rightPageIndex) + 1,
                        logicalSecondOneBased: max(settings.leftPageIndex, settings.rightPageIndex) + 1,
                        fileExtension: settings.outputFormat.fileExtension
                    )
                }

                guard panel.runModal() == .OK, let destination = panel.url else { return }
                isExporting = true
                isCancelling = false
                statusMessage = "Exporting…"

                exportTask = Task {
                    defer {
                        isExporting = false
                        isCancelling = false
                        exportTask = nil
                    }
                    do {
                        if let originalData {
                            try await Task.detached(priority: .userInitiated) {
                                try ExportService.exportOriginalBytes(originalData, to: destination, sourceDocumentURL: sourceURL)
                            }.value
                        } else {
                            let image = try await renderExport(settings)
                            try await Task.detached(priority: .userInitiated) {
                                try ExportService.exportRenderedImage(
                                    image, format: settings.outputFormat, jpegQuality: settings.jpegQuality,
                                    to: destination, sourceDocumentURL: sourceURL
                                )
                            }.value
                        }
                        persistExportPreferences(settings, directoryURL: destination.deletingLastPathComponent())
                        statusMessage = "Saved to \(destination.lastPathComponent)."
                    } catch is CancellationError {
                        statusMessage = "Export cancelled."
                    } catch {
                        statusMessage = error.localizedDescription
                    }
                }
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func runRangeExport() {
        guard !isExporting else { return }
        let indices: [Int]
        do {
            indices = try PageRangeParser.parse(rangeText, totalPages: session.totalPages)
        } catch {
            statusMessage = error.localizedDescription
            return
        }

        let settings = exportSettings
        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL
        let activeSession = session

        switch batchTarget {
        case .imagesFolder:
            let panel = NSOpenPanel()
            configurePanelInitialDirectory(panel)
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Selected Here"
            guard panel.runModal() == .OK, let dirURL = panel.url else { return }

            isExporting = true
            isCancelling = false
            exportProgress = 0
            statusMessage = "Exporting \(indices.count) pages…"

            exportTask = Task {
                defer {
                    isExporting = false
                    isCancelling = false
                    exportTask = nil
                }
                do {
                    _ = try await ExportService.batchExport(
                        itemCount: indices.count,
                        destinationDirectory: dirURL,
                        sourceDocumentURL: sourceURL,
                        progress: { done, total in
                            Task { @MainActor in
                                exportProgress = Double(done) / Double(max(1, total))
                                statusMessage = "Exported \(done) of \(total)…"
                            }
                        },
                        itemHandler: { i, folder in
                            let pageIdx = indices[i]
                            if settings.operation == .original, let payload = try await activeSession.originalExportPayload(forPage: pageIdx) {
                                try Task.checkCancellation()
                                let name = ExportNaming.singlePageFilename(
                                    bookTitle: bookTitle, oneBasedPage: pageIdx + 1, fileExtension: payload.fileExtension
                                )
                                return try ExportService.exportNewFile(
                                    payload.data, named: name, in: folder, sourceDocumentURL: sourceURL
                                )
                            } else {
                                let effectiveFormat = settings.outputFormat
                                let cg = try await activeSession.renderExportImage(
                                    forPage: pageIdx, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
                                )
                                try Task.checkCancellation()
                                let name = ExportNaming.singlePageFilename(
                                    bookTitle: bookTitle, oneBasedPage: pageIdx + 1, fileExtension: effectiveFormat.fileExtension
                                )
                                let encoded = try ExportService.encodeImage(cg, format: effectiveFormat, jpegQuality: settings.jpegQuality)
                                return try ExportService.exportNewFile(
                                    encoded, named: name, in: folder, sourceDocumentURL: sourceURL
                                )
                            }
                        }
                    )
                    persistExportPreferences(settings, directoryURL: dirURL)
                    statusMessage = "Exported \(indices.count) files."
                } catch is CancellationError {
                    statusMessage = "Batch export cancelled."
                } catch {
                    statusMessage = error.localizedDescription
                }
            }

        case .pdf:
            let panel = NSSavePanel()
            configurePanelInitialDirectory(panel)
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = "\(ExportNaming.sanitizeBookTitle(bookTitle))_subset.pdf"
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            isExporting = true
            isCancelling = false
            exportProgress = 0
            statusMessage = "Creating PDF subset (\(indices.count) pages)…"

            exportTask = Task {
                defer {
                    isExporting = false
                    isCancelling = false
                    exportTask = nil
                }
                do {
                    try await DocumentSubsetExporter.exportSubsetPDF(
                        pageIndices: indices,
                        engine: activeSession.engine,
                        sourceURL: sourceURL,
                        destinationURL: dest,
                        renderPage: { pageIdx in
                            try await activeSession.renderExportImage(
                                forPage: pageIdx, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
                            )
                        },
                        progress: { done, total in
                            Task { @MainActor in
                                exportProgress = Double(done) / Double(max(1, total))
                                statusMessage = "Processed \(done) of \(total)…"
                            }
                        }
                    )
                    persistExportPreferences(settings, directoryURL: dest.deletingLastPathComponent())
                    statusMessage = "Saved subset PDF to \(dest.lastPathComponent)."
                } catch is CancellationError {
                    statusMessage = "PDF subset export cancelled."
                } catch {
                    statusMessage = error.localizedDescription
                }
            }

        case .cbz:
            let panel = NSSavePanel()
            configurePanelInitialDirectory(panel)
            panel.allowedContentTypes = [UTType(filenameExtension: "cbz") ?? .zip]
            panel.nameFieldStringValue = "\(ExportNaming.sanitizeBookTitle(bookTitle))_subset.cbz"
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            isExporting = true
            isCancelling = false
            exportProgress = 0
            statusMessage = "Creating CBZ subset (\(indices.count) pages)…"

            exportTask = Task {
                defer {
                    isExporting = false
                    isCancelling = false
                    exportTask = nil
                }
                do {
                    try await DocumentSubsetExporter.exportSubsetCBZ(
                        pageIndices: indices,
                        sourceURL: sourceURL,
                        destinationURL: dest,
                        format: settings.outputFormat,
                        jpegQuality: settings.jpegQuality,
                        preferOriginal: settings.operation == .original,
                        originalPayload: { pageIdx in
                            try await activeSession.originalExportPayload(forPage: pageIdx)
                        },
                        renderPage: { pageIdx in
                            try await activeSession.renderExportImage(
                                forPage: pageIdx, pdfDPI: settings.pdfDPI, backgroundColor: settings.backgroundColor
                            )
                        },
                        progress: { done, total in
                            Task { @MainActor in
                                exportProgress = Double(done) / Double(max(1, total))
                                statusMessage = "Packed \(done) of \(total)…"
                            }
                        }
                    )
                    persistExportPreferences(settings, directoryURL: dest.deletingLastPathComponent())
                    statusMessage = "Saved subset CBZ to \(dest.lastPathComponent)."
                } catch is CancellationError {
                    statusMessage = "CBZ subset export cancelled."
                } catch {
                    statusMessage = error.localizedDescription
                }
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
        return try await Task.detached(priority: .userInitiated) {
            try SpreadCompositor.composite(left: left, right: right, options: settings.spreadOptions)
        }.value
    }

    private func copyResultToClipboard() {
        let settings = exportSettings
        Task {
            do {
                let image = try await renderExport(settings)
                let nsImg = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
                statusMessage = "Copied image to clipboard."
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }
}

private struct PageNumberStepperField: View {
    let label: String
    @Binding var pageIndex: Int
    let totalPages: Int

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(
                "",
                value: Binding(
                    get: { pageIndex + 1 },
                    set: { newVal in
                        pageIndex = max(0, min(max(0, totalPages - 1), newVal - 1))
                    }
                ),
                format: .number
            )
            .textFieldStyle(.roundedBorder)
            .frame(width: 56)
            .monospacedDigit()
            Stepper(
                "",
                value: Binding(
                    get: { pageIndex },
                    set: { pageIndex = max(0, min(max(0, totalPages - 1), $0)) }
                ),
                in: 0...max(0, totalPages - 1)
            )
            .labelsHidden()
            Text("/ \(max(1, totalPages))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct SpreadInteractiveCropOverlay: View {
    let previewImageSize: CGSize
    let leftSourceSize: CGSize
    let rightSourceSize: CGSize
    let gutterPixels: Int
    @Binding var leftCrop: EdgeInsetsPx
    @Binding var rightCrop: EdgeInsetsPx

    @State private var activeDragStart: (key: String, value: Int)?

    var body: some View {
        GeometryReader { geo in
            let fitRect = fittedRect(imageSize: previewImageSize, in: geo.size)
            let totalWidth = max(1, fitRect.width)
            let midX = fitRect.minX + totalWidth / 2.0

            ZStack {
                // Left page interactive handles
                pageCropHandles(
                    sideKey: "L",
                    rect: CGRect(x: fitRect.minX, y: fitRect.minY, width: totalWidth / 2.0, height: fitRect.height),
                    sourceSize: leftSourceSize,
                    crop: $leftCrop
                )

                // Right page interactive handles
                pageCropHandles(
                    sideKey: "R",
                    rect: CGRect(x: midX, y: fitRect.minY, width: totalWidth / 2.0, height: fitRect.height),
                    sourceSize: rightSourceSize,
                    crop: $rightCrop
                )
            }
        }
    }

    private func pageCropHandles(
        sideKey: String,
        rect: CGRect,
        sourceSize: CGSize,
        crop: Binding<EdgeInsetsPx>
    ) -> some View {
        let maxCropX = max(0, Int(sourceSize.width * 0.45))
        let maxCropY = max(0, Int(sourceSize.height * 0.45))
        let pxPerPtX = sourceSize.width / max(1, rect.width)
        let pxPerPtY = sourceSize.height / max(1, rect.height)

        return ZStack {
            Rectangle()
                .strokeBorder(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)

            // Left handle
            dragPill(vertical: true)
                .position(x: rect.minX + 6, y: rect.midY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-left"
                            let start = startValue(for: key, current: crop.wrappedValue.left)
                            let deltaPx = Int((value.translation.width * pxPerPtX).rounded())
                            crop.wrappedValue.left = max(0, min(maxCropX, start + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            // Right handle
            dragPill(vertical: true)
                .position(x: rect.maxX - 6, y: rect.midY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-right"
                            let start = startValue(for: key, current: crop.wrappedValue.right)
                            let deltaPx = Int((-value.translation.width * pxPerPtX).rounded())
                            crop.wrappedValue.right = max(0, min(maxCropX, start + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            // Top handle
            dragPill(vertical: false)
                .position(x: rect.midX, y: rect.minY + 6)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-top"
                            let start = startValue(for: key, current: crop.wrappedValue.top)
                            let deltaPx = Int((value.translation.height * pxPerPtY).rounded())
                            crop.wrappedValue.top = max(0, min(maxCropY, start + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            // Bottom handle
            dragPill(vertical: false)
                .position(x: rect.midX, y: rect.maxY - 6)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-bottom"
                            let start = startValue(for: key, current: crop.wrappedValue.bottom)
                            let deltaPx = Int((-value.translation.height * pxPerPtY).rounded())
                            crop.wrappedValue.bottom = max(0, min(maxCropY, start + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )
        }
    }

    private func startValue(for key: String, current: Int) -> Int {
        if let active = activeDragStart, active.key == key {
            return active.value
        }
        activeDragStart = (key, current)
        return current
    }

    private func dragPill(vertical: Bool) -> some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(width: vertical ? 6 : 26, height: vertical ? 26 : 6)
            .shadow(color: .black.opacity(0.3), radius: 2)
            .contentShape(Rectangle().inset(by: -8))
    }

    private func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return .zero
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }
}
