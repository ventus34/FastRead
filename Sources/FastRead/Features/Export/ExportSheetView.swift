@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ExportSheetLaunchConfig: Identifiable {
    let id = UUID()
    let initialMode: ExportOperation
    let leftPageIndex: Int
    let rightPageIndex: Int
    let batchIndices: [Int]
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

    @State private var previewImage: NSImage?
    @State private var outputSizeText: String = "—"
    @State private var statusMessage: String?
    @State private var isExporting = false
    @State private var isCancelling = false
    @State private var exportProgress: Double = 0
    @State private var previewTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?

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
                .frame(width: 320)
            }

            Divider()

            HStack {
                if config.batchIndices.count > 1 && operation != .spread {
                    Button("Export \(config.batchIndices.count) Selected to Folder…") {
                        runBatchExport()
                    }
                    .disabled(isExporting)
                }

                Spacer()

                if operation != .original {
                    Button("Copy to Clipboard") {
                        copyResultToClipboard()
                    }
                    .disabled(isExporting)
                }

                Button("Save As…") {
                    runSingleFileExport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting)
            }
            .padding()
        }
        .frame(width: 880, height: 600)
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
                HStack {
                    Picker("Left", selection: $leftPageIndex) {
                        ForEach(0..<session.totalPages, id: \.self) { i in
                            Text("Page \(i + 1)").tag(i)
                        }
                    }
                    Button {
                        swap(&leftPageIndex, &rightPageIndex)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .help("Swap Left and Right Pages")
                    Picker("Right", selection: $rightPageIndex) {
                        ForEach(0..<session.totalPages, id: \.self) { i in
                            Text("Page \(i + 1)").tag(i)
                        }
                    }
                }
            } else {
                Picker("Page", selection: $leftPageIndex) {
                    ForEach(0..<session.totalPages, id: \.self) { i in
                        Text("Page \(i + 1)").tag(i)
                    }
                }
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

    private func cropGrid(crop: Binding<EdgeInsetsPx>) -> some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 4) {
            GridRow {
                Stepper("T:\(crop.wrappedValue.top)", value: crop.top, in: 0...1000, step: 10)
                Stepper("B:\(crop.wrappedValue.bottom)", value: crop.bottom, in: 0...1000, step: 10)
            }
            GridRow {
                Stepper("L:\(crop.wrappedValue.left)", value: crop.left, in: 0...1000, step: 10)
                Stepper("R:\(crop.wrappedValue.right)", value: crop.right, in: 0...1000, step: 10)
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

    private func persistExportPreferences(directoryURL: URL) {
        var data = AppPreferences.shared.data
        data.lastExportJPEGQuality = jpegQuality
        data.lastExportPDFDPI = pdfDPI
        data.lastExportGutter = gutterPixels
        if format != .original {
            data.lastExportFormat = format.rawValue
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
                        pdfDPI: dpi,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    outputSizeText = "\(cg.width) × \(cg.height) px"
                case .spread:
                    let leftCG = try await session.renderExportImage(
                        forPage: leftIdx,
                        pdfDPI: dpi,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    let rightCG = try await session.renderExportImage(
                        forPage: rightIdx,
                        pdfDPI: dpi,
                        backgroundColor: bg
                    )
                    guard !Task.isCancelled else { return }
                    let comp = try SpreadCompositor.composite(left: leftCG, right: rightCG, options: spreadOpts)
                    guard !Task.isCancelled else { return }
                    previewImage = NSImage(cgImage: comp, size: NSSize(width: comp.width, height: comp.height))
                    outputSizeText = "\(comp.width) × \(comp.height) px"
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = error.localizedDescription
            }
        }
    }

    private func runSingleFileExport() {
        let panel = NSSavePanel()
        configurePanelInitialDirectory(panel)
        Task {
            let suggestedName: String
            switch operation {
            case .original:
                let ext = (try? await session.originalExportPayload(forPage: leftPageIndex)?.fileExtension) ?? "png"
                suggestedName = ExportNaming.singlePageFilename(
                    bookTitle: session.metadata.title,
                    oneBasedPage: leftPageIndex + 1,
                    fileExtension: ext
                )
            case .renderedPage:
                let effectiveFormat = format == .original ? .png : format
                if let utType = effectiveFormat.utType {
                    panel.allowedContentTypes = [utType]
                }
                suggestedName = ExportNaming.singlePageFilename(
                    bookTitle: session.metadata.title,
                    oneBasedPage: leftPageIndex + 1,
                    fileExtension: effectiveFormat.fileExtension
                )
            case .spread:
                let effectiveFormat = format == .original ? .png : format
                if let utType = effectiveFormat.utType {
                    panel.allowedContentTypes = [utType]
                }
                let lo = min(leftPageIndex, rightPageIndex) + 1
                let hi = max(leftPageIndex, rightPageIndex) + 1
                suggestedName = ExportNaming.spreadFilename(
                    bookTitle: session.metadata.title,
                    logicalFirstOneBased: lo,
                    logicalSecondOneBased: hi,
                    fileExtension: effectiveFormat.fileExtension
                )
            }
            panel.nameFieldStringValue = suggestedName

            guard panel.runModal() == .OK, let destURL = panel.url else { return }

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
                    try Task.checkCancellation()
                    switch operation {
                    case .original:
                        guard let payload = try await session.originalExportPayload(forPage: leftPageIndex) else {
                            throw DocumentError.exportFailed("Original asset export is not available for this page.")
                        }
                        try Task.checkCancellation()
                        try ExportService.exportOriginalBytes(payload.data, to: destURL, sourceDocumentURL: session.sourceURL)
                    case .renderedPage:
                        let img = try await session.renderExportImage(
                            forPage: leftPageIndex,
                            pdfDPI: pdfDPI,
                            backgroundColor: backgroundChoice.rgba
                        )
                        try Task.checkCancellation()
                        try ExportService.exportRenderedImage(
                            img,
                            format: format,
                            jpegQuality: jpegQuality,
                            to: destURL,
                            sourceDocumentURL: session.sourceURL
                        )
                    case .spread:
                        let leftCG = try await session.renderExportImage(
                            forPage: leftPageIndex,
                            pdfDPI: pdfDPI,
                            backgroundColor: backgroundChoice.rgba
                        )
                        try Task.checkCancellation()
                        let rightCG = try await session.renderExportImage(
                            forPage: rightPageIndex,
                            pdfDPI: pdfDPI,
                            backgroundColor: backgroundChoice.rgba
                        )
                        try Task.checkCancellation()
                        _ = try ExportService.exportSpread(
                            left: leftCG,
                            right: rightCG,
                            options: currentSpreadOptions(),
                            format: format,
                            jpegQuality: jpegQuality,
                            to: destURL,
                            sourceDocumentURL: session.sourceURL
                        )
                    }
                    persistExportPreferences(directoryURL: destURL.deletingLastPathComponent())
                    statusMessage = "Saved to \(destURL.lastPathComponent)."
                } catch is CancellationError {
                    statusMessage = "Export cancelled."
                } catch {
                    statusMessage = error.localizedDescription
                }
            }
        }
    }

    private func runBatchExport() {
        let panel = NSOpenPanel()
        configurePanelInitialDirectory(panel)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Selected Here"
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }

        let indices = config.batchIndices
        let op = operation
        let fmt = format
        let quality = jpegQuality
        let dpi = pdfDPI
        let bg = backgroundChoice.rgba
        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL
        let activeSession = session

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
                        if op == .original, let payload = try await activeSession.originalExportPayload(forPage: pageIdx) {
                            try Task.checkCancellation()
                            let name = ExportNaming.singlePageFilename(
                                bookTitle: bookTitle,
                                oneBasedPage: pageIdx + 1,
                                fileExtension: payload.fileExtension
                            )
                            let dest = ExportNaming.uniqueFileURL(in: folder, filename: name)
                            try ExportService.exportOriginalBytes(payload.data, to: dest, sourceDocumentURL: sourceURL)
                            return dest
                        } else {
                            let effectiveFormat = fmt == .original ? .png : fmt
                            let cg = try await activeSession.renderExportImage(
                                forPage: pageIdx,
                                pdfDPI: dpi,
                                backgroundColor: bg
                            )
                            try Task.checkCancellation()
                            let name = ExportNaming.singlePageFilename(
                                bookTitle: bookTitle,
                                oneBasedPage: pageIdx + 1,
                                fileExtension: effectiveFormat.fileExtension
                            )
                            let dest = ExportNaming.uniqueFileURL(in: folder, filename: name)
                            try ExportService.exportRenderedImage(
                                cg,
                                format: effectiveFormat,
                                jpegQuality: quality,
                                to: dest,
                                sourceDocumentURL: sourceURL
                            )
                            return dest
                        }
                    }
                )
                persistExportPreferences(directoryURL: dirURL)
                statusMessage = "Batch export finished (\(indices.count) files)."
            } catch is CancellationError {
                statusMessage = "Batch export cancelled."
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func copyResultToClipboard() {
        Task {
            do {
                let cg: CGImage
                if operation == .spread {
                    let leftCG = try await session.renderExportImage(
                        forPage: leftPageIndex,
                        pdfDPI: pdfDPI,
                        backgroundColor: backgroundChoice.rgba
                    )
                    let rightCG = try await session.renderExportImage(
                        forPage: rightPageIndex,
                        pdfDPI: pdfDPI,
                        backgroundColor: backgroundChoice.rgba
                    )
                    cg = try SpreadCompositor.composite(left: leftCG, right: rightCG, options: currentSpreadOptions())
                } else {
                    cg = try await session.renderExportImage(
                        forPage: leftPageIndex,
                        pdfDPI: pdfDPI,
                        backgroundColor: backgroundChoice.rgba
                    )
                }
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
                statusMessage = "Copied image to clipboard."
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }
}
