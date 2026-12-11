@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

struct WelcomeView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var recentDocs: [RecentDocumentEntry] = []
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
                    Text("Native, offline, non-destructive reader for CBZ, image folders, PDF, and EPUB.")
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
                            Text("Drop CBZ, PDF, EPUB, or Image Folder here")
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
                                recentDocs = await ReadingStateStore.shared.recentDocuments()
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
                        Button {
                            openRecent(entry)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: iconName(for: entry.format))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.body)
                                        .lineLimit(1)
                                    Text(entry.canonicalPath)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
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
            Task {
                recentDocs = await ReadingStateStore.shared.recentDocuments()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                recentDocs = await ReadingStateStore.shared.recentDocuments()
            }
        }
        .task {
            recentDocs = await ReadingStateStore.shared.recentDocuments()
        }
    }

    private func openRecent(_ entry: RecentDocumentEntry) {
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
        NSDocumentController.shared.noteNewRecentDocumentURL(resolvedURL)
        openWindow(id: "reader", value: resolvedURL)
    }

    private func openFileOrFolder() {
        let panel = NSOpenPanel()
        panel.title = "Open Document or Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.pdf, .epub, .folder, .zip]
        if let cbzType = UTType(filenameExtension: "cbz") {
            types.append(cbzType)
        }
        panel.allowedContentTypes = types

        if panel.runModal() == .OK {
            for url in panel.urls {
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                openWindow(id: "reader", value: url)
            }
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
                        NSDocumentController.shared.noteNewRecentDocumentURL(url)
                        openWindow(id: "reader", value: url)
                    }
                }
            }
        }
        return handled
    }

    private func iconName(for format: DocumentFormat) -> String {
        switch format {
        case .cbz: return "doc.zipper"
        case .imageFolder: return "folder"
        case .pdf: return "doc.richtext"
        case .epubFixed, .epubReflowable: return "book"
        }
    }
}
