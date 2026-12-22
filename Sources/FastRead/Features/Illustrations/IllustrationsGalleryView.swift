@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

struct IllustrationsGalleryView: View {
    let session: ReaderSession
    let source: IllustrationSource
    @Bindable var browser: IllustrationBrowserState
    let onClose: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var preview: Preview?
    @State private var failedPreviewPath: String?
    @State private var showsActualSize = false
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var isExporting = false
    @State private var exportStatus: String?
    @State private var isCancellingExport = false
    @State private var exportedCount = 0
    @State private var galleryDisappeared = false
    @State private var exportTask: Task<Void, Never>?

    private struct Preview {
        let id: String
        let path: String
        let image: NSImage

        var filename: String { (path as NSString).lastPathComponent }
    }

    private let columns = [GridItem(.adaptive(minimum: 146, maximum: 224), spacing: 14)]

    private var previewItemID: String? { browser.showsGrid ? nil : browser.current?.id }

    private func isLoadingPreview(_ item: IllustrationItem) -> Bool {
        preview?.id != item.id && failedPreviewPath != item.id
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()

            Group {
                if let items = browser.items {
                    if items.isEmpty {
                        emptyGallery
                    } else if browser.showsGrid {
                        thumbnailGrid(items)
                    } else if let item = browser.current {
                        previewPane(item)
                    }
                } else if let error = browser.loadError {
                    ContentUnavailableView("Unable to Find Illustrations", systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ProgressView("Finding illustrations…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let items = browser.items, !items.isEmpty {
                Divider()
                if browser.showsGrid {
                    gridFooter(items)
                } else if let item = browser.current {
                    previewFooter(item, count: items.count)
                }
            }

            if let message = exportStatus {
                Divider()
                HStack(spacing: 12) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if isExporting {
                        Button(isCancellingExport ? "Cancelling…" : "Cancel Export") {
                            isCancellingExport = true
                            exportStatus = "Cancelling export…"
                            exportTask?.cancel()
                        }
                        .disabled(isCancellingExport)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await browser.load(from: source) }
        .task(id: previewItemID) {
            if let item = browser.current, !browser.showsGrid {
                await loadPreview(for: item)
            }
        }
        .onChange(of: browser.items) { _, items in
            selectedIDs.formIntersection((items ?? []).map(\.id))
        }
        .onChange(of: browser.showsGrid) { _, showsGrid in
            if !showsGrid { finishSelecting() }
        }
        .onAppear { galleryDisappeared = false }
        .onDisappear {
            galleryDisappeared = true
            exportTask?.cancel()
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Label("Back to Book", systemImage: "chevron.left")
            }
            .keyboardShortcut(.cancelAction)

            Spacer(minLength: 4)

            Button {
                browser.showsGrid.toggle()
            } label: {
                Label(browser.showsGrid ? "Single Image" : "Thumbnails",
                      systemImage: browser.showsGrid ? "photo" : "square.grid.2x2")
            }
            .disabled(browser.current == nil)

            Menu {
                Toggle("Hide Small Images", isOn: $browser.hidesSmallImages)
                Toggle("Hide Duplicates", isOn: $browser.hidesDuplicates)
            } label: {
                Label("Filter Illustrations", systemImage: "line.3.horizontal.decrease")
                    .labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .help("Filter Illustrations")
            .disabled(browser.items == nil)

            Menu {
                if browser.showsGrid {
                    Button(isSelecting ? "Done Selecting" : "Select Images for Export") {
                        if isSelecting {
                            finishSelecting()
                        } else {
                            isSelecting = true
                        }
                    }
                } else if let item = browser.current {
                    Toggle("Actual Size (100%)", isOn: $showsActualSize)
                    Button("Read This Section") { openInBook(item) }
                    Divider()
                    Button("Export Original…") { exportOriginal(item) }
                        .disabled(isLoadingPreview(item))
                }
            } label: {
                Label("Illustration Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .help("Illustration Actions")
            .disabled(browser.current == nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private var emptyGallery: some View {
        ContentUnavailableView {
            Label("No Illustrations", systemImage: "photo.on.rectangle")
        } description: {
            Text(browser.hidesSmallImages || browser.hidesDuplicates
                 ? "No images match the current filters."
                 : "FastRead found no embedded images to display in this document.")
        } actions: {
            if browser.hidesSmallImages || browser.hidesDuplicates {
                Button("Show All Images") {
                    browser.hidesSmallImages = false
                    browser.hidesDuplicates = false
                }
            }
        }
    }

    private func previewPane(_ item: IllustrationItem) -> some View {
        GeometryReader { geometry in
            Group {
                if failedPreviewPath == item.id {
                    ContentUnavailableView("Unable to Display Image", systemImage: "photo.badge.exclamationmark")
                } else if let preview, preview.id == item.id {
                    let imageView = Group {
                        if showsActualSize {
                            ScrollView([.horizontal, .vertical]) {
                                Image(nsImage: preview.image)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: preview.image.size.width / displayScale,
                                           height: preview.image.size.height / displayScale)
                                    .accessibilityLabel(item.filename)
                                    .padding(16)
                                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                            }
                            .id(preview.id)
                        } else {
                            Image(nsImage: preview.image)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .accessibilityLabel(item.filename)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .padding(20)
                        }
                    }
                    imageView
                        .onDrag {
                            dragProvider(for: item, fallbackImage: preview.image)
                        }
                } else {
                    ProgressView("Loading illustration…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contextMenu {
                Button(showsActualSize ? "Fit Image" : "Actual Size (100%)") {
                    showsActualSize.toggle()
                }
                Button("Read This Section") { openInBook(item) }
                Button("Export Original…") { exportOriginal(item) }
                    .disabled(isLoadingPreview(item))
            }
        }
    }

    private func previewFooter(_ item: IllustrationItem, count: Int) -> some View {
        HStack(spacing: 14) {
            Button {
                browser.step(-1)
            } label: {
                Label("Previous Illustration", systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
            }
            .help("Previous Illustration (←)")
            .disabled(!browser.hasPrevious)

            VStack(spacing: 2) {
                Text("\(browser.index + 1) of \(count)")
                    .font(.callout.monospacedDigit())
                    .accessibilityIdentifier("illustration-position")
                Text("\(item.chapterTitle) · \(item.pixelWidth)×\(item.pixelHeight) px")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)

            Button {
                browser.step(1)
            } label: {
                Label("Next Illustration", systemImage: "chevron.right")
                    .labelStyle(.iconOnly)
            }
            .help("Next Illustration (→)")
            .disabled(!browser.hasNext)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func thumbnailGrid(_ items: [IllustrationItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(items) { item in
                        let selected = isSelecting ? selectedIDs.contains(item.id) : browser.current?.id == item.id
                        Button {
                            if isSelecting {
                                if !selectedIDs.insert(item.id).inserted { selectedIDs.remove(item.id) }
                            } else {
                                browser.show(item)
                            }
                        } label: {
                            IllustrationThumbnail(source: source, item: item, selected: selected)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(item.id)
                        .onDrag {
                            dragProvider(for: item, fallbackImage: nil)
                        }
                        .contextMenu {
                            Button("Open Illustration") { browser.show(item) }
                            Button("Read This Section") { openInBook(item) }
                            Button("Export Original…") { exportOriginal(item) }
                        }
                    }
                }
                .padding(14)
            }
            .onAppear {
                if let id = browser.current?.id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func gridFooter(_ items: [IllustrationItem]) -> some View {
        HStack(spacing: 12) {
            Group {
                if isSelecting {
                    Text("\(selectedIDs.count) selected")
                } else {
                    Text("^[\(items.count) illustration](inflect: true)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer()
            if isSelecting {
                Button("Select All") { selectedIDs = Set(items.map(\.id)) }
                    .disabled(isExporting)
                Button("Export Selected…") { exportSelected() }
                    .disabled(selectedIDs.isEmpty || isExporting)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private func dragProvider(for item: IllustrationItem, fallbackImage: NSImage?) -> NSItemProvider {
        let provider = NSItemProvider()
        let src = source
        let title = session.metadata.title
        let tempName = ExportNaming.illustrationFilename(
            bookTitle: title,
            oneBasedIndex: item.occurrenceIndex,
            fileExtension: item.fileExtension.isEmpty ? "png" : item.fileExtension
        )
        provider.suggestedName = tempName
        provider.registerFileRepresentation(
            forTypeIdentifier: (UTType(filenameExtension: item.fileExtension) ?? .image).identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            Task {
                do {
                    let raw = try await Self.readRawData(from: src, item: item)
                    let tempURL = try CanvasSupport.writeTempDragFile(data: raw, suggestedFilename: tempName)
                    completion(tempURL, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        if let fallbackImage {
            provider.registerObject(fallbackImage, visibility: .all)
        }
        return provider
    }

    private static func readRawData(from source: IllustrationSource, item: IllustrationItem) async throws -> Data {
        switch source {
        case .epub(let epub):
            return try await epub.rawAssetData(at: item.archivePath)
        case .pdf(let pdf):
            return try await pdf.rawIllustrationData(id: item.id)
        }
    }

    private func loadPreview(for item: IllustrationItem) async {
        guard preview?.id != item.id else { return }
        failedPreviewPath = nil
        do {
            let image: CGImage
            switch source {
            case .epub(let epub):
                image = try await epub.decodedIllustration(at: item.archivePath)
            case .pdf(let pdf):
                image = try await pdf.decodedIllustration(id: item.id)
            }
            guard !Task.isCancelled, previewItemID == item.id else { return }
            preview = Preview(
                id: item.id,
                path: item.filename,
                image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            )
        } catch {
            if !Task.isCancelled, previewItemID == item.id { failedPreviewPath = item.id }
        }
    }

    private func openInBook(_ item: IllustrationItem) {
        session.applyLocator(item.locator)
        onClose()
    }

    private func finishSelecting() {
        isSelecting = false
        selectedIDs.removeAll()
        if !isExporting { exportStatus = nil }
    }

    private func exportOriginal(_ item: IllustrationItem) {
        let panel = NSSavePanel()
        if let dir = CanvasSupport.resolveExportDirectoryURL(from: session.preferences) {
            panel.directoryURL = dir
        }
        panel.nameFieldStringValue = ExportNaming.illustrationFilename(
            bookTitle: session.metadata.title,
            oneBasedIndex: item.occurrenceIndex,
            fileExtension: item.fileExtension
        )
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let src = source
        let sourceURL = session.sourceURL
        Task {
            do {
                let raw = try await Self.readRawData(from: src, item: item)
                try await ExportService.runCancellable {
                    try ExportService.exportOriginalBytes(raw, to: destination, sourceDocumentURL: sourceURL)
                }
                CanvasSupport.saveExportDirectoryBookmark(destination.deletingLastPathComponent(), to: session.preferences)
                exportStatus = "Saved \(destination.lastPathComponent)."
            } catch is CancellationError {
                return
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func exportSelected() {
        let chosen = (browser.items ?? []).filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty, !isExporting else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let directory = panel.url else { return }

        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL
        let src = source
        isExporting = true
        exportStatus = "Exporting illustrations…"
        isCancellingExport = false
        exportedCount = 0
        exportTask = Task {
            defer {
                isExporting = false
                isCancellingExport = false
                exportTask = nil
            }
            do {
                _ = try await ExportService.batchExport(
                    itemCount: chosen.count,
                    destinationDirectory: directory,
                    sourceDocumentURL: sourceURL,
                    itemHandler: { index, directory in
                        let item = chosen[index]
                        let raw = try await Self.readRawData(from: src, item: item)
                        try Task.checkCancellation()
                        let name = ExportNaming.illustrationFilename(
                            bookTitle: bookTitle,
                            oneBasedIndex: item.occurrenceIndex,
                            fileExtension: item.fileExtension
                        )
                        let saved = try await ExportService.runCancellable {
                            try ExportService.exportNewFile(
                                raw, named: name, in: directory, sourceDocumentURL: sourceURL
                            )
                        }
                        await MainActor.run {
                            exportedCount += 1
                            if !isCancellingExport { exportStatus = "Exported \(exportedCount) of \(chosen.count)…" }
                        }
                        return saved
                    }
                )
                exportStatus = "Exported \(chosen.count) original files."
            } catch is CancellationError {
                exportStatus = "Export cancelled. \(exportedCount) of \(chosen.count) files saved."
                if galleryDisappeared, exportedCount > 0 { session.errorBannerMessage = exportStatus }
            } catch {
                exportStatus = "\(error.localizedDescription) \(exportedCount) of \(chosen.count) files saved."
                if galleryDisappeared { session.errorBannerMessage = exportStatus }
            }
        }
    }
}

private struct IllustrationThumbnail: View {
    let source: IllustrationSource
    let item: IllustrationItem
    let selected: Bool

    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.10))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(6)
                } else if failed {
                    Image(systemName: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 154)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            Text(item.filename)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.filename)
        .accessibilityHint(item.chapterTitle)
        .task(id: item.id, priority: .utility) {
            guard image == nil, !failed else { return }
            do {
                let pixels: CGImage
                switch source {
                case .epub(let epub):
                    pixels = try await epub.illustrationThumbnail(at: item.archivePath, maxPixelSize: 420)
                case .pdf(let pdf):
                    pixels = try await pdf.illustrationThumbnail(id: item.id, maxPixelSize: 420)
                }
                guard !Task.isCancelled else { return }
                image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { image = nil }
    }
}
