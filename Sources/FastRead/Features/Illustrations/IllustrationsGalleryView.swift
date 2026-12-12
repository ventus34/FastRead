@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct IllustrationsGalleryView: View {
    let session: ReaderSession
    let epub: EPUBDocumentEngine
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

    private struct Preview {
        let path: String
        let image: NSImage

        var filename: String { (path as NSString).lastPathComponent }
    }

    private let columns = [GridItem(.adaptive(minimum: 146, maximum: 224), spacing: 14)]

    private var previewPath: String? { browser.showsGrid ? nil : browser.current?.archivePath }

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
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await browser.load(from: epub) }
        .task(id: previewPath) {
            if let previewPath { await loadPreview(at: previewPath) }
        }
        .onChange(of: browser.items) { _, items in
            selectedIDs.formIntersection((items ?? []).map(\.id))
        }
        .onChange(of: browser.showsGrid) { _, showsGrid in
            if !showsGrid { finishSelecting() }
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
                 : "FastRead found no images to display in this EPUB.")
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
            let isLoading = preview?.path != item.archivePath && failedPreviewPath != item.archivePath
            Group {
                if failedPreviewPath == item.archivePath {
                    ContentUnavailableView("Unable to Display Image", systemImage: "photo.badge.exclamationmark")
                } else if let preview {
                    if showsActualSize {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: preview.image)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: preview.image.size.width / displayScale,
                                       height: preview.image.size.height / displayScale)
                                .accessibilityLabel(preview.filename)
                                .padding(16)
                                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                        }
                        .id(preview.path)
                    } else {
                        Image(nsImage: preview.image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .accessibilityLabel(preview.filename)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(20)
                    }
                } else {
                    ProgressView("Loading illustration…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if isLoading, preview != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Loading illustration")
                        .padding(12)
                }
            }
            .contextMenu {
                Button(showsActualSize ? "Fit Image" : "Actual Size (100%)") {
                    showsActualSize.toggle()
                }
                Button("Read This Section") { openInBook(item) }
                Button("Export Original…") { exportOriginal(item) }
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
                Text(item.chapterTitle)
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
                            IllustrationThumbnail(epub: epub, item: item, selected: selected)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(item.id)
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
                if let exportStatus {
                    Text(exportStatus)
                } else if isSelecting {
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

    private func loadPreview(at path: String) async {
        guard preview?.path != path else { return }
        failedPreviewPath = nil
        do {
            let image = try await epub.decodedIllustration(at: path)
            guard !Task.isCancelled, previewPath == path else { return }
            preview = Preview(path: path, image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
        } catch {
            if !Task.isCancelled, previewPath == path { failedPreviewPath = path }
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
        panel.nameFieldStringValue = ExportNaming.illustrationFilename(
            bookTitle: session.metadata.title,
            oneBasedIndex: item.occurrenceIndex,
            fileExtension: item.fileExtension
        )
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            do {
                let raw = try await epub.rawAssetData(at: item.archivePath)
                try ExportService.exportOriginalBytes(raw, to: destination, sourceDocumentURL: session.sourceURL)
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func exportSelected() {
        let chosen = (browser.items ?? []).filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let directory = panel.url else { return }

        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL
        isExporting = true
        exportStatus = "Exporting illustrations…"
        Task {
            defer { isExporting = false }
            do {
                _ = try await ExportService.batchExport(
                    itemCount: chosen.count,
                    destinationDirectory: directory,
                    sourceDocumentURL: sourceURL,
                    progress: { done, total in
                        Task { @MainActor in
                            if isExporting { exportStatus = "Exported \(done) of \(total)…" }
                        }
                    },
                    itemHandler: { index, directory in
                        let item = chosen[index]
                        let raw = try await epub.rawAssetData(at: item.archivePath)
                        let name = ExportNaming.illustrationFilename(
                            bookTitle: bookTitle,
                            oneBasedIndex: item.occurrenceIndex,
                            fileExtension: item.fileExtension
                        )
                        return try ExportService.exportNewFile(
                            raw, named: name, in: directory, sourceDocumentURL: sourceURL
                        )
                    }
                )
                exportStatus = "Exported \(chosen.count) original files."
            } catch {
                exportStatus = error.localizedDescription
            }
        }
    }
}

private struct IllustrationThumbnail: View {
    let epub: EPUBDocumentEngine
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
        .task(id: item.archivePath, priority: .utility) {
            guard image == nil, !failed else { return }
            do {
                let pixels = try await epub.illustrationThumbnail(at: item.archivePath, maxPixelSize: 420)
                guard !Task.isCancelled else { return }
                image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { image = nil }
    }
}
