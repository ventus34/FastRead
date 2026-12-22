@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

struct WelcomeView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var recentDocs: [RecentDocumentEntry] = []
    @State private var existingPaths: Set<String> = []
    @State private var covers: [String: NSImage] = [:]
    @State private var isDropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("FastRead")
                        .font(.system(size: 30, weight: .bold, design: .default))
                    Text("Open. Read. Extract.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Native, offline, non-destructive reader for CBZ, CBR, CB7, image folders, PDF, and EPUB.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                VStack(spacing: 10) {
                    Button(action: openFileOrFolder) {
                        Label("Open File or Folder…", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                                style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                            )
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
                            )
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.down.doc")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("Drop books or folders here")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 18)
                    }
                    .frame(height: 82)
                }
            }
            .padding(28)
            .frame(width: 300)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Recent Documents")
                        .font(.headline)
                    Spacer()
                    if !recentDocs.isEmpty {
                        Button("Clear") {
                            Task {
                                try? await ReadingStateStore.shared.clearRecentDocuments()
                                await reloadRecentDocs()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                if recentDocs.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "books.vertical")
                            .font(.system(size: 28))
                            .foregroundStyle(.tertiary)
                        Text("No recent books yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    List(recentDocs) { entry in
                        let exists = existingPaths.contains(entry.canonicalPath)
                        Button {
                            openRecent(entry)
                        } label: {
                            HStack(spacing: 10) {
                                coverThumb(for: entry)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(entry.title)
                                            .font(.body)
                                            .lineLimit(1)
                                        if !exists {
                                            Text("Missing")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    Text((entry.canonicalPath as NSString).abbreviatingWithTildeInPath)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let fraction = entry.progressFraction, fraction.isFinite {
                                        HStack(spacing: 6) {
                                            ProgressView(value: min(1, max(0, fraction)))
                                                .controlSize(.mini)
                                                .frame(width: 72)
                                            if let summary = entry.positionSummary {
                                                Text(summary)
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                }
                                Spacer()
                                Text(entry.format.displayName)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(exists ? 1.0 : 0.65)
                        .contextMenu {
                            Button("Open") { openRecent(entry) }
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.canonicalPath)])
                            }
                            .disabled(!exists)
                            Button("Copy Path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.canonicalPath, forType: .string)
                            }
                            Divider()
                            Button("Remove from Recent", role: .destructive) {
                                Task {
                                    try? await ReadingStateStore.shared.removeRecentDocument(canonicalPath: entry.canonicalPath)
                                    await reloadRecentDocs()
                                }
                            }
                        }
                        .task(id: entry.canonicalPath) {
                            await loadCoverIfNeeded(for: entry)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onReceive(NotificationCenter.default.publisher(for: ReadingStateStore.didChangeNotification)) { _ in
            Task { await reloadRecentDocs() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await reloadRecentDocs() }
        }
        .task {
            await reloadRecentDocs()
        }
    }

    private func reloadRecentDocs() async {
        let docs = await ReadingStateStore.shared.recentDocuments()
        let paths = docs.map(\.canonicalPath)
        let present = await Task.detached(priority: .utility) {
            Set(paths.filter { FileManager.default.fileExists(atPath: $0) })
        }.value
        recentDocs = docs
        existingPaths = present
    }

    @ViewBuilder
    private func coverThumb(for entry: RecentDocumentEntry) -> some View {
        if let nsImg = covers[entry.canonicalPath] {
            Image(nsImage: nsImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 30, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 0.5)
                )
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.1))
                Image(systemName: iconName(for: entry.format))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 30, height: 40)
        }
    }

    private func loadCoverIfNeeded(for entry: RecentDocumentEntry) async {
        guard covers[entry.canonicalPath] == nil else { return }
        let url = resolveURL(for: entry)
        if let data = await CoverThumbnailService.shared.coverImageData(for: url, maxPixelSize: 120),
           let nsImg = NSImage(data: data) {
            covers[entry.canonicalPath] = nsImg
        }
    }

    private func resolveURL(for entry: RecentDocumentEntry) -> URL {
        var resolvedURL = URL(fileURLWithPath: entry.canonicalPath)
        if let bookmark = entry.securityScopedBookmark {
            var isStale = false
            if let restored = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                resolvedURL = restored
            }
        }
        return resolvedURL
    }

    private func openRecent(_ entry: RecentDocumentEntry) {
        let resolvedURL = resolveURL(for: entry)
        if entry.format == .imageFolder {
            openWindow(id: "image-folder", value: resolvedURL)
        } else {
            openWindow(id: "reader", value: resolvedURL)
        }
    }

    private func openFileOrFolder() {
        for url in ReaderSourcePicker.choose() {
            openWindow(id: "reader", value: url)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        openWindow(id: "reader", value: url)
                    }
                }
            }
        }
        return handled
    }

    private func iconName(for format: DocumentFormat) -> String {
        switch format {
        case .cbz, .cbr, .cb7: return "doc.zipper"
        case .imageFolder: return "folder"
        case .pdf: return "doc.richtext"
        case .epubFixed, .epubReflowable: return "book"
        }
    }
}
