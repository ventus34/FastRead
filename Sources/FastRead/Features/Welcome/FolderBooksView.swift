import FastReadCore
import SwiftUI

struct FolderBooksView: View {
    let folder: URL
    let books: [FolderBook]
    let hasImages: Bool
    @Environment(\.openWindow) private var openWindow
    @State private var selection: URL?
    @State private var search = ""

    private var visibleBooks: [FolderBook] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? books : books.filter { $0.relativePath.localizedStandardContains(query) }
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
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: URL.self) { urls in
                    if let url = urls.first {
                        Button("Open Book") { openWindow(id: "reader", value: url) }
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
        .frame(minWidth: 380, minHeight: 280)
    }

    private func bookRow(_ book: FolderBook) -> some View {
        let subfolder = (book.relativePath as NSString).deletingLastPathComponent
        let icon = switch book.formatLabel {
        case "EPUB": "book.closed"
        case "PDF": "doc.richtext"
        default: "doc.zipper"
        }

        return HStack(spacing: 12) {
            Image(systemName: icon)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .lineLimit(1)
                if !subfolder.isEmpty {
                    Text(subfolder)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            Text(book.formatLabel)
                .font(.caption)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .help(book.relativePath)
    }
}
