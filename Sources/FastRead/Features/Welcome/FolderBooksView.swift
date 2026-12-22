@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct FolderBooksView: View {
    enum SortOrder: String, CaseIterable, Identifiable {
        case name = "Name"
        case modified = "Date Modified"
        case size = "Size"
        case format = "Format"

        var id: String { rawValue }
    }

    let folder: URL
    let books: [FolderBook]
    let hasImages: Bool
    @Environment(\.openWindow) private var openWindow
    @State private var selection: URL?
    @State private var search = ""
    @State private var sortOrder: SortOrder = .name
    @State private var covers: [URL: NSImage] = [:]
    @State private var progressByPath: [String: Double] = [:]
    @State private var progressRefreshID = 0
    @State private var visibleBooks: [FolderBook] = []

    private func recomputeVisibleBooks() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? books : books.filter { $0.relativePath.localizedStandardContains(query) }
        switch sortOrder {
        case .name:
            visibleBooks = filtered.sorted { NaturalSort.compare($0.relativePath, $1.relativePath) == .orderedAscending }
        case .modified:
            visibleBooks = filtered.sorted { $0.modificationDate > $1.modificationDate }
        case .size:
            visibleBooks = filtered.sorted { $0.fileSize > $1.fileSize }
        case .format:
            visibleBooks = filtered.sorted {
                if $0.formatLabel != $1.formatLabel { return $0.formatLabel < $1.formatLabel }
                return NaturalSort.compare($0.relativePath, $1.relativePath) == .orderedAscending
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if visibleBooks.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(visibleBooks, selection: $selection) { book in
                    bookRow(book)
                        .tag(book.id)
                        .task(id: book.url) {
                            await loadCover(for: book)
                        }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: URL.self) { urls in
                    if let url = urls.first {
                        Button("Open Book") { openWindow(id: "reader", value: url) }
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                } primaryAction: { urls in
                    if let url = urls.first {
                        openWindow(id: "reader", value: url)
                    }
                }
            }

            Divider()
            HStack {
                Text(visibleBooks.count == books.count ? "\(books.count) books" : "\(visibleBooks.count) of \(books.count) books")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Picker("Sort", selection: $sortOrder) {
                    ForEach(SortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
                Spacer()
                if hasImages {
                    Button("Open as Image Folder") {
                        openWindow(id: "image-folder", value: folder)
                    }
                }
                Button("Open Book") {
                    if let selection { openWindow(id: "reader", value: selection) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!visibleBooks.contains { $0.id == selection })
            }
            .padding(12)
            .background(.bar)
        }
        .searchable(text: $search, prompt: "Filter books")
        .navigationTitle(folder.lastPathComponent)
        .navigationSubtitle("Choose a book")
        .frame(minWidth: 460, minHeight: 320)
        .onAppear { recomputeVisibleBooks() }
        .onReceive(NotificationCenter.default.publisher(for: ReadingStateStore.didChangeNotification)) { _ in
            progressRefreshID &+= 1
        }
        .task(id: progressRefreshID) {
            let progress = await ReadingStateStore.shared.savedProgress()
            guard !Task.isCancelled else { return }
            progressByPath = progress
        }
        .onChange(of: search) { _, _ in recomputeVisibleBooks() }
        .onChange(of: sortOrder) { _, _ in recomputeVisibleBooks() }
        .onChange(of: books) { _, _ in recomputeVisibleBooks() }
    }

    private func bookRow(_ book: FolderBook) -> some View {
        let subfolder = (book.relativePath as NSString).deletingLastPathComponent
        let icon = switch book.formatLabel {
        case "EPUB": "book.closed"
        case "PDF": "doc.richtext"
        default: "doc.zipper"
        }
        let progress = progressByPath[book.url.path]

        return HStack(spacing: 12) {
            if let nsImg = covers[book.url] {
                Image(nsImage: nsImg)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 28, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: icon)
                    .frame(width: 28, height: 38)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if !subfolder.isEmpty {
                        Text(subfolder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if book.fileSize > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(book.fileSize), countStyle: .file))
                    }
                    if let progress, progress.isFinite {
                        Text("\(Int((min(1, max(0, progress)) * 100).rounded()))% read")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(book.formatLabel)
                .font(.caption)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .help(book.relativePath)
    }

    private func loadCover(for book: FolderBook) async {
        if covers[book.url] == nil,
           let data = await CoverThumbnailService.shared.coverImageData(for: book.url, maxPixelSize: 120),
           let nsImg = NSImage(data: data) {
            covers[book.url] = nsImg
        }
    }
}
