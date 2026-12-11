@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct IllustrationsGalleryView: View {
    @Bindable var session: ReaderSession
    @Environment(\.dismiss) private var dismiss

    @State private var items: [IllustrationItem] = []
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var inFlightThumbIDs: Set<String> = []
    @State private var visibleThumbIDs: Set<String> = []
    @State private var selectedIDs: Set<String> = []
    @State private var hideSmallOrnaments = true
    @State private var hideDuplicates = true
    @State private var previewItem: IllustrationItem?
    @State private var previewFullImage: NSImage?
    @State private var exportProgressText: String?

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 14)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Illustrations Only")
                        .font(.headline)
                    Text("\(items.count) image\(items.count == 1 ? "" : "s") extracted losslessly from EPUB")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Hide Ornaments", isOn: $hideSmallOrnaments)
                Toggle("Hide Duplicates", isOn: $hideDuplicates)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            if items.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text("No illustrations match the current filters")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(items) { item in
                            let isSelected = selectedIDs.contains(item.id)
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    if let thumb = thumbnails[item.id] {
                                        Image(nsImage: thumb)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(height: 150)
                                            .frame(maxWidth: .infinity)
                                            .background(Color.secondary.opacity(0.08))
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    } else {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(Color.secondary.opacity(0.1))
                                            .frame(height: 150)
                                            .onAppear { loadThumb(for: item) }
                                    }

                                    HStack(spacing: 4) {
                                        Button {
                                            openPreview(item)
                                        } label: {
                                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                                .font(.caption2.weight(.semibold))
                                                .padding(4)
                                                .background(.ultraThinMaterial, in: Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .help("Preview Full Resolution")

                                        Text(item.fileExtension.uppercased())
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(.ultraThinMaterial, in: Capsule())
                                    }
                                    .padding(6)
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2.5)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if NSEvent.modifierFlags.contains(.option) {
                                        openPreview(item)
                                    } else if isSelected {
                                        selectedIDs.remove(item.id)
                                    } else {
                                        selectedIDs.insert(item.id)
                                    }
                                }
                                .onAppear {
                                    visibleThumbIDs.insert(item.id)
                                    loadThumb(for: item)
                                }
                                .onDisappear {
                                    visibleThumbIDs.remove(item.id)
                                    pruneOffscreenThumbnailsIfNeeded()
                                }
                                .contextMenu {
                                    Button("Preview Full Resolution") { openPreview(item) }
                                    Button("Go to Location in Book") {
                                        session.applyLocator(item.locator)
                                        dismiss()
                                    }
                                    Divider()
                                    Button("Export Original File…") { exportSingleOriginal(item) }
                                }

                                Text(item.filename)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text("\(item.pixelWidth) × \(item.pixelHeight) · \(item.chapterTitle)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding()
                }
            }

            Divider()

            HStack {
                if let progress = exportProgressText {
                    Text(progress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(selectedIDs.count) selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Select All") {
                    selectedIDs = Set(items.map(\.id))
                }
                Button("Export Selected (Original)…") {
                    exportSelectedToFolder()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIDs.isEmpty)
            }
            .padding()
        }
        .frame(width: 780, height: 600)
        .onChange(of: hideSmallOrnaments) { _, _ in reloadItems() }
        .onChange(of: hideDuplicates) { _, _ in reloadItems() }
        .task { reloadItems() }
        .sheet(item: $previewItem) { item in
            VStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.filename).font(.headline)
                        Text("\(item.pixelWidth) × \(item.pixelHeight) · \(ByteCountFormatter.string(fromByteCount: Int64(item.byteSize), countStyle: .file)) · Original \(item.fileExtension.uppercased())")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Go to Book Location") {
                        session.applyLocator(item.locator)
                        previewItem = nil
                        dismiss()
                    }
                    Button("Export Original…") { exportSingleOriginal(item) }
                        .buttonStyle(.borderedProminent)
                    Button("Close") { previewItem = nil }
                }
                if let img = previewFullImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding()
            .frame(width: 720, height: 560)
        }
    }

    private func reloadItems() {
        guard case .epub(let epub) = session.engine else { return }
        Task {
            items = await epub.illustrations(
                hideSmallOrnaments: hideSmallOrnaments,
                hideDuplicates: hideDuplicates
            )
            selectedIDs = selectedIDs.intersection(Set(items.map(\.id)))
        }
    }

    private func pruneOffscreenThumbnailsIfNeeded() {
        let maxResident = 120
        guard thumbnails.count > maxResident else { return }
        for key in Array(thumbnails.keys) where !visibleThumbIDs.contains(key) {
            thumbnails.removeValue(forKey: key)
            if thumbnails.count <= maxResident / 2 {
                break
            }
        }
    }

    private func loadThumb(for item: IllustrationItem) {
        guard thumbnails[item.id] == nil,
              !inFlightThumbIDs.contains(item.id),
              case .epub(let epub) = session.engine else { return }
        inFlightThumbIDs.insert(item.id)
        Task {
            defer { inFlightThumbIDs.remove(item.id) }
            if let raw = try? await epub.rawAssetData(at: item.archivePath),
               let cg = try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: 280) {
                thumbnails[item.id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                pruneOffscreenThumbnailsIfNeeded()
            }
        }
    }

    private func openPreview(_ item: IllustrationItem) {
        previewFullImage = nil
        previewItem = item
        guard case .epub(let epub) = session.engine else { return }
        Task {
            if let raw = try? await epub.rawAssetData(at: item.archivePath),
               let cg = try? ImageDecoder.decodeImage(data: raw) {
                previewFullImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }

    private func exportSingleOriginal(_ item: IllustrationItem) {
        guard case .epub(let epub) = session.engine else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ExportNaming.illustrationFilename(
            bookTitle: session.metadata.title,
            oneBasedIndex: item.occurrenceIndex,
            fileExtension: item.fileExtension
        )
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        Task {
            do {
                let raw = try await epub.rawAssetData(at: item.archivePath)
                try ExportService.exportOriginalBytes(raw, to: destURL, sourceDocumentURL: session.sourceURL)
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func exportSelectedToFolder() {
        guard case .epub(let epub) = session.engine else { return }
        let chosen = items.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        let bookTitle = session.metadata.title
        let sourceURL = session.sourceURL

        Task {
            do {
                _ = try await ExportService.batchExport(
                    itemCount: chosen.count,
                    destinationDirectory: folderURL,
                    sourceDocumentURL: sourceURL,
                    progress: { done, total in
                        Task { @MainActor in
                            exportProgressText = "Exported \(done) of \(total)…"
                        }
                    },
                    itemHandler: { idx, dir in
                        let item = chosen[idx]
                        let raw = try await epub.rawAssetData(at: item.archivePath)
                        let name = ExportNaming.illustrationFilename(
                            bookTitle: bookTitle,
                            oneBasedIndex: item.occurrenceIndex,
                            fileExtension: item.fileExtension
                        )
                        let dest = ExportNaming.uniqueFileURL(in: dir, filename: name)
                        try ExportService.exportOriginalBytes(raw, to: dest, sourceDocumentURL: sourceURL)
                        return dest
                    }
                )
                exportProgressText = "Exported \(chosen.count) original files."
            } catch {
                exportProgressText = error.localizedDescription
            }
        }
    }
}
