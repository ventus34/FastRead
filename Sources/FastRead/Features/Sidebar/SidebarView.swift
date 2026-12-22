@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

enum SidebarTab: String, CaseIterable, Identifiable {
    case thumbnails = "Pages"
    case contents = "Contents"
    case bookmarks = "Bookmarks"
    case search = "Search"
    case notes = "Notes"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .thumbnails: "rectangle.grid.1x2"
        case .contents: "list.bullet"
        case .bookmarks: "bookmark"
        case .search: "magnifyingglass"
        case .notes: "note.text"
        }
    }
}

enum SidebarBatchExportTarget {
    case images
    case pdf
    case cbz
}

struct SidebarView: View {
    @Bindable var session: ReaderSession
    let onOpenExportSelected: (Set<Int>, SidebarBatchExportTarget) -> Void
    let onOpenIllustrations: () -> Void
    let onAddNoteForCurrentLocation: () -> Void
    let onRestoreReaderFocus: () -> Void

    @State private var selectedTab: SidebarTab = .thumbnails
    @State private var isSelectingPages = false
    @State private var selectionAnchorIndex: Int?
    @State private var thumbnails: [Int: NSImage] = [:]
    private struct ThumbnailTaskEntry {
        let id: UUID
        let task: Task<Void, Never>
    }

    @State private var thumbnailTasks: [Int: ThumbnailTaskEntry] = [:]
    @State private var visibleThumbnailIndices: Set<Int> = []
    @State private var editingBookmarkID: UUID?
    @State private var editBookmarkTitle = ""
    @State private var editBookmarkNote = ""
    @State private var editingAnnotationID: UUID?
    @State private var editAnnotationNote = ""
    @State private var editAnnotationColor: AnnotationColor = .yellow

    var availableTabs: [SidebarTab] {
        var tabs: [SidebarTab] = []
        if session.capabilities.supportsThumbnails {
            tabs.append(.thumbnails)
        }
        if session.capabilities.supportsTOC {
            tabs.append(.contents)
        }
        if session.capabilities.supportsBookmarks {
            tabs.append(.bookmarks)
        }
        if session.capabilities.supportsSearch {
            tabs.append(.search)
        }
        tabs.append(.notes)
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()

            switch selectedTab {
            case .thumbnails:
                thumbnailsView
            case .contents:
                tocView
            case .bookmarks:
                bookmarksView
            case .search:
                searchResultsView
            case .notes:
                notesView
            }

            if session.illustrationSource != nil {
                Divider()
                Button {
                    onOpenIllustrations()
                } label: {
                    Label("Illustrations", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(10)
            }
        }
        .onAppear {
            if !availableTabs.contains(selectedTab), let first = availableTabs.first {
                selectedTab = first
            }
        }
        .onDisappear {
            for entry in thumbnailTasks.values { entry.task.cancel() }
            thumbnailTasks.removeAll()
        }
    }

    private var tabBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(availableTabs) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        Label(tab.rawValue, systemImage: tab.systemImage)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.accentColor.opacity(0.16))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(tab.rawValue)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            Text(selectedTab.rawValue)
                .font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var thumbnailsView: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle(isOn: $isSelectingPages) {
                    Text(isSelectingPages ? "Selecting" : "Select")
                        .font(.caption)
                }
                .toggleStyle(.button)
                .controlSize(.small)

                if !session.selectedSidebarPageIndices.isEmpty {
                    Text("\(session.selectedSidebarPageIndices.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()

                if !session.selectedSidebarPageIndices.isEmpty {
                    Menu("Export") {
                        Button("Export Images…") {
                            onOpenExportSelected(session.selectedSidebarPageIndices, .images)
                        }
                        Button("Export as PDF…") {
                            onOpenExportSelected(session.selectedSidebarPageIndices, .pdf)
                        }
                        Button("Export as CBZ…") {
                            onOpenExportSelected(session.selectedSidebarPageIndices, .cbz)
                        }
                    }
                    .controlSize(.small)

                    Button("Clear") {
                        session.selectedSidebarPageIndices.removeAll()
                        selectionAnchorIndex = nil
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(0..<session.totalPages, id: \.self) { idx in
                            let isCurrent = session.currentSpread?.contains(idx) ?? (session.currentPageIndex == idx)
                            let isSelected = session.selectedSidebarPageIndices.contains(idx)
                            Button {
                                if isSelectingPages || NSEvent.modifierFlags.contains(.command) {
                                    if isSelected {
                                        session.selectedSidebarPageIndices.remove(idx)
                                    } else {
                                        session.selectedSidebarPageIndices.insert(idx)
                                    }
                                    selectionAnchorIndex = idx
                                } else if NSEvent.modifierFlags.contains(.shift),
                                          let anchor = selectionAnchorIndex ?? session.selectedSidebarPageIndices.min() {
                                    let lo = min(anchor, idx)
                                    let hi = max(anchor, idx)
                                    session.selectedSidebarPageIndices.formUnion(lo...hi)
                                } else {
                                    session.jumpToPage(idx)
                                    onRestoreReaderFocus()
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    ZStack {
                                        if let nsImg = thumbnails[idx] {
                                            Image(nsImage: nsImg)
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(height: 136)
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                        } else {
                                            RoundedRectangle(cornerRadius: 4)
                                                .fill(Color.secondary.opacity(0.1))
                                                .frame(width: 96, height: 136)
                                                .onAppear { loadThumbnail(for: idx) }
                                        }
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .stroke(
                                                isSelected ? Color.accentColor : (isCurrent ? Color.primary.opacity(0.75) : Color.clear),
                                                lineWidth: isSelected ? 2.5 : 1.5
                                            )
                                    )
                                    .onAppear {
                                        visibleThumbnailIndices.insert(idx)
                                        loadThumbnail(for: idx)
                                    }
                                    .onDisappear {
                                        visibleThumbnailIndices.remove(idx)
                                        pruneOffscreenThumbnailsIfNeeded()
                                    }

                                    Text("Page \(idx + 1)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(isCurrent ? .primary : .secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                            .onDrag {
                                pageDragProvider(for: idx)
                            }
                        }
                    }
                    .padding(10)
                }
                .onAppear {
                    proxy.scrollTo(session.currentPageIndex, anchor: .center)
                }
                .onChange(of: session.currentPageIndex) { _, newPage in
                    if !visibleThumbnailIndices.contains(newPage) {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            proxy.scrollTo(newPage, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var tocView: some View {
        let activeChapter = session.currentChapterTitle()
        return List(session.toc, children: \.optionalChildren) { item in
            let isActive = isTOCMatch(item, activeTitle: activeChapter)
            Button {
                session.applyLocator(item.locator)
                onRestoreReaderFocus()
            } label: {
                Text(item.title)
                    .font(.callout.weight(isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .listStyle(.sidebar)
    }

    private var bookmarksView: some View {
        Group {
            if session.bookmarks.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "bookmark")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("No Bookmarks")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Press ⌘B to bookmark the current position.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
            } else {
                List {
                    ForEach(session.bookmarks) { bm in
                        HStack(alignment: .top) {
                            Button {
                                session.applyLocator(bm.locator)
                                onRestoreReaderFocus()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bm.title)
                                        .font(.callout)
                                        .lineLimit(2)
                                    if let note = bm.note, !note.isEmpty {
                                        Text(note)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Text(bm.createdAt, style: .date)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            Button {
                                editBookmarkTitle = bm.title
                                editBookmarkNote = bm.note ?? ""
                                editingBookmarkID = bm.id
                            } label: {
                                Image(systemName: "pencil")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .popover(isPresented: Binding(
                                get: { editingBookmarkID == bm.id },
                                set: { if !$0 { editingBookmarkID = nil } }
                            )) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Edit Bookmark")
                                        .font(.caption.weight(.semibold))
                                    TextField("Title", text: $editBookmarkTitle)
                                        .frame(width: 210)
                                    TextField("Optional note", text: $editBookmarkNote)
                                        .frame(width: 210)
                                    HStack {
                                        Spacer()
                                        Button("Save") {
                                            session.updateBookmark(bm.id, title: editBookmarkTitle, note: editBookmarkNote)
                                            editingBookmarkID = nil
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(12)
                            }

                            Button {
                                session.removeBookmark(bm)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var searchResultsView: some View {
        Group {
            if session.isSearching {
                VStack(spacing: 8) {
                    Spacer()
                    ProgressView("Searching…")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if session.searchResults.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text(session.searchQuery.isEmpty ? "No Active Search" : "No Matches")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Press ⌘F to search text in this document.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
            } else {
                List(Array(session.searchResults.enumerated()), id: \.element.id) { idx, result in
                    let isSelected = idx == session.activeSearchResultIndex
                    Button {
                        session.selectSearchResult(at: idx)
                        onRestoreReaderFocus()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(result.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                Spacer()
                                Text("#\(idx + 1)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Text(result.snippet)
                                .font(.caption)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
                }
                .listStyle(.plain)
            }
        }
    }

    private var notesView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("Add Note…") {
                    onAddNoteForCurrentLocation()
                }
                .controlSize(.small)

                Spacer()

                if !session.annotations.isEmpty || !session.bookmarks.isEmpty {
                    Button {
                        let md = session.exportAnnotationsMarkdown()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(md, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .help("Copy Notes as Markdown")
                    .controlSize(.small)

                    Button {
                        exportMarkdownFile()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .help("Export Notes as Markdown…")
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()

            if session.annotations.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "highlighter")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("No Highlights or Notes")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Use ⌘⇧H to highlight text in EPUB or ⌘⇧N to add a note on any page.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
            } else {
                List {
                    ForEach(session.annotations) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(swiftColor(for: item.color))
                                    .frame(width: 8, height: 8)
                                Text(item.chapterTitle ?? "Note")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    editAnnotationNote = item.note
                                    editAnnotationColor = item.color
                                    editingAnnotationID = item.id
                                } label: {
                                    Image(systemName: "pencil")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .popover(isPresented: Binding(
                                    get: { editingAnnotationID == item.id },
                                    set: { if !$0 { editingAnnotationID = nil } }
                                )) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("Edit Note")
                                            .font(.caption.weight(.semibold))
                                        Picker("Color", selection: $editAnnotationColor) {
                                            ForEach(AnnotationColor.allCases) { c in
                                                Text(c.displayName).tag(c)
                                            }
                                        }
                                        .pickerStyle(.segmented)
                                        TextEditor(text: $editAnnotationNote)
                                            .font(.callout)
                                            .frame(width: 240, height: 90)
                                        HStack {
                                            Spacer()
                                            Button("Save") {
                                                session.updateAnnotation(item.id, note: editAnnotationNote, color: editAnnotationColor)
                                                editingAnnotationID = nil
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }
                                    }
                                    .padding(12)
                                }

                                Button {
                                    session.removeAnnotation(item)
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                session.applyLocator(item.locator)
                                onRestoreReaderFocus()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    if !item.quote.isEmpty {
                                        Text("“\(item.quote)”")
                                            .font(.caption)
                                            .italic()
                                            .lineLimit(3)
                                    }
                                    if !item.note.isEmpty {
                                        Text(item.note)
                                            .font(.callout)
                                            .lineLimit(4)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 3)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func swiftColor(for color: AnnotationColor) -> Color {
        switch color {
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .pink: return .pink
        }
    }

    private func exportMarkdownFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.plainText]
        panel.nameFieldStringValue = "\(ExportNaming.sanitizeBookTitle(session.metadata.title))_notes.md"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let md = session.exportAnnotationsMarkdown()
        let sourceURL = session.sourceURL
        Task.detached(priority: .userInitiated) {
            do {
                try ExportService.validateDestination(dest, sourceDocumentURL: sourceURL)
                try Data(md.utf8).write(to: dest, options: .atomic)
            } catch {
                await MainActor.run {
                    session.errorBannerMessage = error.localizedDescription
                }
            }
        }
    }

    private func pageDragProvider(for pageIndex: Int) -> NSItemProvider {
        let provider = NSItemProvider()
        let canOrig = session.canExportOriginal(forPage: pageIndex)
        let title = session.metadata.title
        let currentSession = session
        let ext = canOrig ? (session.originalFileExtension(forPage: pageIndex) ?? "png") : "png"
        let suggested = ExportNaming.singlePageFilename(bookTitle: title, oneBasedPage: pageIndex + 1, fileExtension: ext)
        provider.suggestedName = suggested
        provider.registerFileRepresentation(
            forTypeIdentifier: (UTType(filenameExtension: ext) ?? .image).identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            Task.detached(priority: .userInitiated) {
                do {
                    let data: Data
                    let actualName: String
                    if canOrig, let orig = try await currentSession.originalExportPayload(forPage: pageIndex) {
                        data = orig.data
                        actualName = ExportNaming.singlePageFilename(
                            bookTitle: title, oneBasedPage: pageIndex + 1, fileExtension: orig.fileExtension
                        )
                    } else {
                        let cg = try await currentSession.renderExportImage(forPage: pageIndex, pdfDPI: 300)
                        data = try ExportService.encodeImage(cg, format: .png)
                        actualName = ExportNaming.singlePageFilename(
                            bookTitle: title, oneBasedPage: pageIndex + 1, fileExtension: "png"
                        )
                    }
                    let tempURL = try CanvasSupport.writeTempDragFile(data: data, suggestedFilename: actualName)
                    completion(tempURL, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    private func isTOCMatch(_ item: TOCItem, activeTitle: String?) -> Bool {
        if !session.metadata.format.isEPUB {
            if let p = item.locator.pageIndex {
                return p == session.currentPageIndex
            }
            return activeTitle == item.title
        }
        if case .epub(let itemHref, let itemAnchor, _, _) = item.locator,
           case .epub(let epub) = session.engine,
           let currentHref = epub.spineHref(at: session.activePageIndex) {
            guard itemHref == currentHref else { return false }
            let currentAnchor = session.currentEPUBAnchor
            if let itemAnchor, !itemAnchor.isEmpty {
                if let currentAnchor, !currentAnchor.isEmpty {
                    return currentAnchor == itemAnchor
                }
                return activeTitle == item.title
            }
            return currentAnchor == nil || currentAnchor?.isEmpty == true || activeTitle == item.title
        }
        return activeTitle == item.title
    }

    private func pruneOffscreenThumbnailsIfNeeded() {
        let center = session.currentPageIndex
        for key in Array(thumbnailTasks.keys) where !visibleThumbnailIndices.contains(key) && abs(key - center) > 20 {
            thumbnailTasks.removeValue(forKey: key)?.task.cancel()
        }
        let maxViewResidentThumbnails = 120
        guard thumbnails.count > maxViewResidentThumbnails else { return }
        let candidates = thumbnails.keys
            .filter { !visibleThumbnailIndices.contains($0) }
            .sorted { abs($0 - center) > abs($1 - center) }
        for key in candidates {
            thumbnails.removeValue(forKey: key)
            if thumbnails.count <= maxViewResidentThumbnails / 2 {
                break
            }
        }
    }

    private func loadThumbnail(for index: Int) {
        guard thumbnails[index] == nil, thumbnailTasks[index] == nil else { return }
        let token = UUID()
        let task = Task {
            defer {
                if thumbnailTasks[index]?.id == token {
                    thumbnailTasks.removeValue(forKey: index)
                }
            }
            let cg: CGImage?
            switch session.engine {
            case .image(let img):
                cg = try? await img.thumbnail(at: index, maxPixelSize: 220)
            case .pdf(let pdf):
                cg = try? await pdf.thumbnail(at: index, maxPixelSize: 220)
            case .epub(let epub):
                cg = try? await epub.fixedImageThumbnail(atSpineIndex: index, maxPixelSize: 220)
            }
            guard !Task.isCancelled else { return }
            if let cg {
                thumbnails[index] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                pruneOffscreenThumbnailsIfNeeded()
            }
        }
        thumbnailTasks[index] = ThumbnailTaskEntry(id: token, task: task)
    }
}

private extension TOCItem {
    var optionalChildren: [TOCItem]? {
        children.isEmpty ? nil : children
    }
}
