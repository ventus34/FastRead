import Foundation

extension ReaderSession {
    // MARK: - Bookmarks, Annotations & Search

    public var isCurrentLocationBookmarked: Bool {
        let loc = currentLocator()
        return bookmarks.contains { $0.locator.isEquivalent(to: loc) }
    }

    public func toggleBookmark() {
        let loc = currentLocator()
        if let existingIdx = bookmarks.firstIndex(where: { $0.locator.isEquivalent(to: loc) }) {
            bookmarks.remove(at: existingIdx)
        } else {
            let label: String
            if metadata.format == .epubReflowable {
                label = "Section \(currentEPUBSpineIndex + 1) (\(Int((progressFraction * 100).rounded()))%)"
            } else {
                label = "Page \(currentPageIndex + 1)"
            }
            bookmarks.append(BookBookmark(title: label, locator: loc))
        }
        scheduleSave()
    }

    /// Toggles a bookmark for a specific page without moving the reader viewport.
    public func toggleBookmark(forPage pageIndex: Int) {
        let clamped = clampedPageIndex(pageIndex)
        let loc: ReadingLocator
        let label: String
        switch engine {
        case .image(let img):
            loc = img.locator(forPage: clamped)
            label = "Page \(clamped + 1)"
        case .pdf:
            loc = .pdf(pageIndex: clamped, verticalFraction: nil)
            label = "Page \(clamped + 1)"
        case .epub(let epub):
            guard let href = epub.spineHref(at: clamped) else { return }
            loc = .epub(resourceHref: href, anchor: nil, textOffset: nil, progression: 0)
            label = "Section \(clamped + 1)"
        }
        if let existingIdx = bookmarks.firstIndex(where: { $0.locator.isEquivalent(to: loc) }) {
            bookmarks.remove(at: existingIdx)
        } else {
            bookmarks.append(BookBookmark(title: label, locator: loc))
        }
        scheduleSave()
    }

    public func updateBookmark(_ id: UUID, title: String, note: String?) {
        guard let idx = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            bookmarks[idx].title = trimmedTitle
        }
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks[idx].note = (trimmedNote?.isEmpty == false) ? trimmedNote : nil
        scheduleSave()
    }

    public func removeBookmark(_ bookmark: BookBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        scheduleSave()
    }

    @discardableResult
    public func addAnnotation(
        locator: ReadingLocator? = nil,
        quote: String,
        note: String = "",
        color: AnnotationColor = .yellow,
        chapterTitle: String? = nil,
        textOffset: Int? = nil,
        textLength: Int? = nil
    ) -> BookAnnotation {
        let resolvedLocator = locator ?? currentLocator()
        let annotation = BookAnnotation(
            locator: resolvedLocator,
            quote: quote,
            note: note,
            color: color,
            chapterTitle: chapterTitle ?? currentChapterTitle(),
            textOffset: textOffset,
            textLength: textLength
        )
        annotations.insert(annotation, at: 0)
        scheduleSave()
        return annotation
    }

    public func updateAnnotation(_ id: UUID, note: String, color: AnnotationColor) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[idx].note = note
        annotations[idx].color = color
        annotations[idx].updatedAt = Date()
        scheduleSave()
    }

    public func removeAnnotation(_ annotation: BookAnnotation) {
        annotations.removeAll { $0.id == annotation.id }
        scheduleSave()
    }

    public func exportAnnotationsMarkdown() -> String {
        AnnotationExporter.exportMarkdown(
            metadata: metadata,
            annotations: annotations,
            bookmarks: bookmarks
        )
    }

    public func currentChapterTitle() -> String? {
        if metadata.format.isEPUB, case .epub(let epub) = engine,
           let href = epub.spineHref(at: activePageIndex) {
            return findTOCTitle(in: toc) { loc in
                if case .epub(let tocHref, _, _, _) = loc { return tocHref == href }
                return false
            } ?? "Section \(activePageIndex + 1)"
        }
        let pageIdx = currentPageIndex
        return findTOCTitle(in: toc) { loc in
            loc.pageIndex == pageIdx
        } ?? "Page \(pageIdx + 1)"
    }

    private func findTOCTitle(in items: [TOCItem], matching predicate: (ReadingLocator) -> Bool) -> String? {
        for item in items {
            if predicate(item.locator) { return item.title }
            if let child = findTOCTitle(in: item.children, matching: predicate) { return child }
        }
        return nil
    }

    public func cancelSearch() {
        searchGeneration &+= 1
        activeSearchTask?.cancel()
        activeSearchTask = nil
        isSearching = false
        searchResults = []
        activeSearchResultIndex = 0
        presentedSearchResult = nil
        clearEPUBSearchHighlightHandler?()
    }

    public func performSearch(_ query: String) async {
        guard !Task.isCancelled else { return }
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchQuery = query
        presentedSearchResult = nil
        searchGeneration &+= 1
        let currentGen = searchGeneration
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, capabilities.supportsSearch else {
            searchResults = []
            activeSearchResultIndex = 0
            isSearching = false
            return
        }

        isSearching = true
        let engineKind = engine
        let task = Task<[SearchResult], Never> {
            switch engineKind {
            case .image:
                return []
            case .pdf(let pdf):
                return await pdf.search(query: trimmed)
            case .epub(let epub):
                return await epub.search(query: trimmed)
            }
        }
        activeSearchTask = task
        let found = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard currentGen == searchGeneration else { return }
        activeSearchTask = nil
        guard !Task.isCancelled else {
            isSearching = false
            return
        }
        isSearching = false
        searchResults = found
        activeSearchResultIndex = 0
        presentActiveSearchResult(recordHistory: true)
    }

    public func selectSearchResult(at index: Int) {
        guard searchResults.indices.contains(index) else { return }
        activeSearchResultIndex = index
        presentActiveSearchResult(recordHistory: false)
    }

    public func nextSearchResult() {
        guard !searchResults.isEmpty else { return }
        activeSearchResultIndex = (activeSearchResultIndex + 1) % searchResults.count
        presentActiveSearchResult(recordHistory: false)
    }

    public func previousSearchResult() {
        guard !searchResults.isEmpty else { return }
        activeSearchResultIndex = (activeSearchResultIndex - 1 + searchResults.count) % searchResults.count
        presentActiveSearchResult(recordHistory: false)
    }

    private func presentActiveSearchResult(recordHistory: Bool) {
        guard searchResults.indices.contains(activeSearchResultIndex) else { return }
        let result = searchResults[activeSearchResultIndex]
        applyLocator(result.locator, recordHistory: recordHistory)
        presentedSearchResult = result
    }
}
